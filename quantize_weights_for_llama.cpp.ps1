$stopwatch = [System.Diagnostics.Stopwatch]::startNew()

Get-Content "./.env" | ForEach {

    $name, $value = $_.split('=', 2)

    if ([string]::IsNullOrWhiteSpace($name) -or $name.Contains('#')) {
        return
    }

    Set-Content env:\$name $value
}

$llamaCppDirectory = Resolve-Path -Path $env:LLAMA_CPP_DIRECTORY
$sourceDirectory = Resolve-Path -Path $env:SOURCE_DIRECTORY
$targetDirectory = Resolve-Path -Path $env:TARGET_DIRECTORY
$importanceMatrixDirectory = Resolve-Path -Path $env:IMPORTANCE_MATRIX_DIRECTORY
$cacheDirectory = Resolve-Path -Path $env:CACHE_DIRECTORY
$trainingDataPath = Resolve-Path -Path $env:TRAINING_DATA
$trainingDataChunks = [System.Convert]::ToInt32($env:TRAINING_DATA_CHUNKS)
$quantizationTypes = $env:QUANTIZATION_TYPES -split ','
$multimodalProjectorTypes = $env:MULTIMODAL_PROJECTOR_TYPES -split ','
$draftQuantizationType = $env:DRAFT_QUANTIZATION_TYPE

# DRAFT_QUANTIZATION_TYPE is a llama-quantize file-type preset (e.g. Q4_0, Q4_K_M)
# used directly for standalone draft files. The in-GGUF MTP / NextN tensor pins use
# --tensor-type, which needs a ggml tensor type, so reduce a K-quant preset to its
# base type here (Q4_K_M -> q4_K; Q4_0 / Q8_0 / IQ4_XS stay as-is).
$draftTensorType = $draftQuantizationType -replace '_K_[SML]$', '_K'

$naturalSort = { [regex]::Replace($_, '\d+', { $args[0].Value.PadLeft(20) }) }
$repositoryDirectories = @(Get-ChildItem -Directory $sourceDirectory -Name | Sort-Object $naturalSort)

$mistralFormatModels = @(
    "Devstral-2-123B-Instruct-2512"
    "Devstral-Small-2-24B-Instruct-2512"
)

# Convert a standalone draft (MTP / NextN head or EAGLE3) to a quantized draft GGUF
# in two steps, mirroring the main-model flow: convert to a high-fidelity
# intermediate in the cache, then quantize to any llama-quantize type. No imatrix is
# computed, so i-quants make llama-quantize error (intended; see README).
function Convert-StandaloneDraft {
    param(
        [Parameter(Mandatory)] [string] $SourceDirectoryPath,
        [Parameter(Mandatory)] [string] $OutputPath,
        [Parameter(Mandatory)] [string] $QuantizationType,
        [string] $TargetModelDir
    )

    $intermediatePath = Join-Path -Path $cacheDirectory -ChildPath "$(Split-Path -Path $SourceDirectoryPath -Leaf).draft.gguf"

    Invoke-Expression "python ${llamaCppDirectory}\convert_hf_to_gguf.py ``
        --outfile '${intermediatePath}' ``
        '${SourceDirectoryPath}' ``
        $(if ($TargetModelDir) {"--target-model-dir '${TargetModelDir}'"})"

    if (!(Test-Path -Path $intermediatePath)) {

        Write-Host "Skipping draft '$(Split-Path -Path $SourceDirectoryPath -Leaf)': the conversion produced no GGUF at ${intermediatePath}. See the converter output above." -ForegroundColor "Red"
        return
    }

    Invoke-Expression "${llamaCppDirectory}\build\bin\Release\llama-quantize.exe ``
        '${intermediatePath}' ``
        '${OutputPath}' ``
        '${QuantizationType}'"

    Remove-Item -Path $intermediatePath -Force
}

# Resolve the target model a draft was trained for to a directory in
# SOURCE_DIRECTORY. EAGLE3 / DFlash / DSpark drafts are not standalone: they reuse
# the target's tokenizer and tap its hidden states, so convert_hf_to_gguf.py needs
# that exact target via --target-model-dir.
#
# The speculators format records the target explicitly; every other vendor records
# nothing at all, leaving the directory name as the only signal. Order matters:
# 'gemma-4-31B-it-speculator.eagle3' strips to 'gemma-4-31B-it-speculator', which
# matches nothing, and resolves only through its verifier field.
function Resolve-DraftTargetRepository {
    param(
        [Parameter(Mandatory)] [string] $RepositoryName,
        [Parameter(Mandatory)] [AllowNull()] [hashtable] $ModelConfig
    )

    $candidates = @()

    $recordedTarget = $ModelConfig.speculators_config.verifier.name_or_path
    if ($recordedTarget) {
        $candidates += Split-Path -Path $recordedTarget -Leaf
    }

    $candidates += $RepositoryName -ireplace '[-_.](assistant|dflash|dspark|eagle3)([-_.]b?\d+)?$', ''

    ForEach ($candidate in $candidates) {

        $match = $repositoryDirectories | Where-Object { $_ -ieq $candidate } | Select-Object -First 1

        if ($match -and $match -ine $RepositoryName) {
            return $match
        }
    }

    return $null
}

# llama-imatrix saves to --output every 10 chunks, so a crashed run would leave a
# truncated matrix that the cache check accepts. It writes to a partial file that
# only a successful run moves into place.
#
# The CPU run hides the GPUs because a CUDA build still allocates compute buffers
# on them at --gpu-layers 0 (https://github.com/ggml-org/llama.cpp/issues/32910).
function Invoke-ImportanceMatrix {
    param(
        [Parameter(Mandatory)] [string] $ModelPath,
        [Parameter(Mandatory)] [string] $OutputPath,
        [switch] $Cpu
    )

    $partialOutputPath = $OutputPath -replace '\.gguf$', '.partial.gguf'

    Write-Host "Computing importance matrix for ${ModelPath} at ${OutputPath} on $(if ($Cpu) {'CPU'} else {'GPU'})..." -ForegroundColor "DarkYellow"

    $visibleDevices = $env:CUDA_VISIBLE_DEVICES
    if ($Cpu) {
        $env:CUDA_VISIBLE_DEVICES = "-1"
    }

    try {
        Invoke-Expression "${llamaCppDirectory}\build\bin\Release\llama-imatrix.exe ``
            --model '${ModelPath}' ``
            --file '${trainingDataPath}' ``
            --chunks ${trainingDataChunks} ``
            --output '${partialOutputPath}' ``
            --nextn ``
            -b 512 ``
            $(if ($Cpu) {'--gpu-layers 0'} else {'--no-host'})"
    } finally {
        $env:CUDA_VISIBLE_DEVICES = $visibleDevices
    }

    if ($LASTEXITCODE -eq 0 -and (Test-Path -Path $partialOutputPath)) {
        Move-Item -Path $partialOutputPath -Destination $OutputPath -Force
    }
}

Write-Host "Quantizing $($repositoryDirectories.Length) large language models." -ForegroundColor "Yellow"

conda activate llama.cpp

ForEach ($repositoryName in $repositoryDirectories) {

    $sourceDirectoryPath = Join-Path -Path $sourceDirectory -ChildPath $repositoryName
    $targetDirectoryPath = Join-Path -Path $targetDirectory -ChildPath $repositoryName

    $isMistralFormat = $repositoryName -In $mistralFormatModels

    if (!(Test-Path -Path $targetDirectoryPath)) {
        New-Item -Path $targetDirectory -Name $repositoryName -ItemType "directory"
    }

    Write-Host "Working on ${repositoryName}..." -ForegroundColor "DarkYellow"

    # Classify on top-level config.json fields only: full models nest draft
    # settings too (AGENTS.md).
    #
    # A standalone MTP / NextN head is converted to a separate draft GGUF (no mmproj,
    # no imatrix) and skips the main quantize path. The "mtp-" prefix marks it as a
    # draft for llama.cpp:
    #   llama-server -m <main>.gguf -md <this>.gguf --spec-type draft-mtp
    $modelConfigPath = Join-Path -Path $sourceDirectoryPath -ChildPath "config.json"

    # -AsHashtable: speculators configs carry an empty-string key in auto_map
    # ("": "...") that ConvertFrom-Json rejects without it.
    $modelConfig = @{}
    if (Test-Path -Path $modelConfigPath) {
        try { $modelConfig = Get-Content -Path $modelConfigPath -Raw | ConvertFrom-Json -AsHashtable }
        catch {
            Write-Host "Cannot read ${modelConfigPath}: $($_.Exception.Message) Processing '${repositoryName}' as a full model, not as a draft." -ForegroundColor "Red"
        }
    }
    if ($modelConfig -isnot [System.Collections.IDictionary]) { $modelConfig = @{} }
    $architecture = @($modelConfig['architectures'])[0]

    if ($architecture -match 'AssistantForCausalLM$' -or $modelConfig.Contains('backbone_hidden_size')) {

        $draftModelPath = Join-Path -Path $targetDirectoryPath -ChildPath "mtp-${repositoryName}.${draftQuantizationType}.gguf"

        if (!(Test-Path -Path $draftModelPath)) {

            Write-Host "Converting draft model ${sourceDirectoryPath} to ${draftModelPath} (${draftQuantizationType})..." -ForegroundColor "DarkYellow"

            Convert-StandaloneDraft -SourceDirectoryPath $sourceDirectoryPath -OutputPath $draftModelPath -QuantizationType $draftQuantizationType
        }

        continue
    }

    # Standalone drafts that, unlike MTP/NextN, need the target model's HF directory
    # (--target-model-dir) for the target's tokenizer and layer/vocab counts. The kind
    # doubles as the file name prefix llama.cpp uses to discover a draft sidecar, and
    # names the --spec-type to run it with (draft-dflash / draft-dspark / draft-eagle3).
    $draftKind = if ($architecture -match 'DSpark') {
        "dspark"
    } elseif ($architecture -match 'DFlash' -or $architecture -in 'MuseGlimmerAssistantModel', 'LiLiCorrDraftModel') {
        "dflash"
    } elseif ($architecture -match 'Eagle3' -or ($modelConfig.Contains('draft_vocab_size') -and $modelConfig['num_hidden_layers'] -eq 1)) {
        "eagle3"
    }

    if ($draftKind) {

        $draftModelPath = Join-Path -Path $targetDirectoryPath -ChildPath "${draftKind}-${repositoryName}.${draftQuantizationType}.gguf"

        if (Test-Path -Path $draftModelPath) {
            continue
        }

        $targetRepositoryName = Resolve-DraftTargetRepository -RepositoryName $repositoryName -ModelConfig $modelConfig

        if (!$targetRepositoryName) {
            $recordedTarget = $modelConfig.speculators_config.verifier.name_or_path
            if ($recordedTarget) {
                Write-Host "Skipping $($draftKind.ToUpper()) draft '${repositoryName}': it was trained for the target model '${recordedTarget}', but no matching directory '$(Split-Path -Path $recordedTarget -Leaf)' exists in ${sourceDirectory}. Such a draft is not standalone - it reuses its target's tokenizer and taps the target's hidden states, so that exact target model must be present to convert. Clone it into '${sourceDirectory}\$(Split-Path -Path $recordedTarget -Leaf)' and re-run." -ForegroundColor "Red"
            } else {
                Write-Host "Skipping $($draftKind.ToUpper()) draft '${repositoryName}': its config.json records no target model, and stripping the draft suffix from the directory name matched no sibling in ${sourceDirectory}. Such a draft needs its specific target model's HuggingFace directory present to convert; provide it in ${sourceDirectory} and name the directory after the target repository." -ForegroundColor "Red"
            }
            continue
        }

        $targetModelDirectoryPath = Join-Path -Path $sourceDirectory -ChildPath $targetRepositoryName

        Write-Host "Converting $($draftKind.ToUpper()) draft ${sourceDirectoryPath} to ${draftModelPath} (${draftQuantizationType}, target ${targetRepositoryName})..." -ForegroundColor "DarkYellow"

        Convert-StandaloneDraft -SourceDirectoryPath $sourceDirectoryPath -OutputPath $draftModelPath -QuantizationType $draftQuantizationType -TargetModelDir $targetModelDirectoryPath

        continue
    }

    $unquantizedModelPath = Join-Path -Path $cacheDirectory -ChildPath "${repositoryName}.gguf"
    $quantizationFailed = $false

    # Note that we are not removing *.importance-matrix.gguf files because
    # they are relatively small but take a _very_ long time to compute.
    $importanceMatrixPath = Join-Path -Path $importanceMatrixDirectory -ChildPath "${repositoryName}.importance-matrix.gguf"

    # Passed ahead of every other --tensor-type rule: the first match wins (AGENTS.md).
    $tensorTypeFilePath = "${PSScriptRoot}\tensor_types\${repositoryName}.txt"

    # If a repository already contains an unquantized GGUF file we are using it directly.
    $unquantizedModelPathFromSource = Join-Path -Path $sourceDirectory -ChildPath $repositoryName | Join-Path -ChildPath "${repositoryName}.gguf"
    $unqantizedModelAvailableInSource = (Test-Path -Path $unquantizedModelPathFromSource)
    if ($unqantizedModelAvailableInSource) {
        Write-Host "Found unquantized model $unquantizedModelPathFromSource in source, skipping conversion..." -ForegroundColor "DarkYellow"
        $unquantizedModelPath = $unquantizedModelPathFromSource
    }

    # We are computing a multimodal projector file for each model to enable vision capabilities.
    ForEach ($multimodalProjectorType in $multimodalProjectorTypes) {

        $multimodalProjectorPath = Join-Path -Path $targetDirectoryPath -ChildPath "mmproj.${repositoryName}.${multimodalProjectorType}.gguf"

        if (!(Test-Path -Path $multimodalProjectorPath)) {

            Write-Host "Creating multimodal projector model from ${sourceDirectoryPath} to ${multimodalProjectorPath}..." -ForegroundColor "DarkYellow"

            Invoke-Expression "python ${llamaCppDirectory}\convert_hf_to_gguf.py ``
                --outfile '${multimodalProjectorPath}' ``
                --outtype '$($multimodalProjectorType.ToLower())' ``
                '${sourceDirectoryPath}' ``
                --mmproj ``
                $(if ($isMistralFormat) {"--mistral-format"})"
        }
    }

    # Every step below consumes the unquantized GGUF, so nothing may run once a
    # conversion has produced no file: llama-imatrix and llama-quantize would each
    # fail on the missing input and bury the actual error in unrelated output.
    $pendingTypes = @($quantizationTypes | Where-Object {
        !(Test-Path -Path (Join-Path -Path $targetDirectoryPath -ChildPath "${repositoryName}.$_.gguf"))
    })

    if ($pendingTypes.Count -gt 0) {

        if (!(Test-Path -Path $unquantizedModelPath)) {

            Write-Host "Converting ${sourceDirectoryPath} to ${unquantizedModelPath}..." -ForegroundColor "DarkYellow"

            Invoke-Expression "python ${llamaCppDirectory}\convert_hf_to_gguf.py ``
                --outfile '${unquantizedModelPath}' ``
                '${sourceDirectoryPath}' ``
                $(if ($isMistralFormat) {"--mistral-format"})"
        }

        if (!(Test-Path -Path $unquantizedModelPath)) {

            Write-Host "Skipping '${repositoryName}': the conversion produced no GGUF at ${unquantizedModelPath}, so there is nothing to compute an importance matrix from or to quantize. See the converter output above." -ForegroundColor "Red"

        } else {

            # We are computing an importance matrix to enhance the quality of the models.
            # https://github.com/ggml-org/llama.cpp/tree/master/tools/imatrix
            if (!(Test-Path -Path $importanceMatrixPath)) {
                Invoke-ImportanceMatrix -ModelPath $unquantizedModelPath -OutputPath $importanceMatrixPath
            }

            if (!(Test-Path -Path $importanceMatrixPath)) {
                Invoke-ImportanceMatrix -ModelPath $unquantizedModelPath -OutputPath $importanceMatrixPath -Cpu
            }

            # llama-imatrix does not traverse MTP / NextN blocks during a standard
            # forward pass, so the transformer tensors inside those blocks get no
            # imatrix coverage. Very-low-bit quants (IQ3_XXS, IQ2_*, IQ1_*) refuse
            # to proceed without imatrix data and abort the whole run. We collect
            # every missing-imatrix tensor name in memory and pin it to
            # DRAFT_QUANTIZATION_TYPE (as the ggml tensor type $draftTensorType) via
            # repeated --tensor-type arguments. The legacy --tensor-type regexes
            # below remain as belt-and-braces. The rule list does not depend on the
            # quantization type, so it is computed once for all of them.
            #
            # Track upstream:
            #   - https://github.com/ggml-org/llama.cpp/pull/23575
            #   - https://github.com/ggml-org/llama.cpp/pull/23258
            #
            # Once one of these lands and the llama.cpp pin in windows_llama.cpp is
            # bumped past it, delete tools\list_missing_imatrix_tensors.py, this
            # block, and the ${missingImatrixOverrides} reference in the quantize
            # call below.
            $missingImatrixOverrides = ""
            if (Test-Path -Path $importanceMatrixPath) {

                Write-Host "Detecting tensors missing from imatrix for ${repositoryName}..." -ForegroundColor "DarkYellow"

                $rules = & python "${PSScriptRoot}\tools\list_missing_imatrix_tensors.py" `
                    --bf16 $unquantizedModelPath `
                    --imatrix $importanceMatrixPath `
                    --quant-type $draftTensorType `
                    --gguf-py-path "${llamaCppDirectory}\gguf-py"

                if ($rules) {
                    $rules | ForEach-Object { Write-Host "  override: $_" -ForegroundColor "DarkGray" }
                    $missingImatrixOverrides = ($rules | ForEach-Object { "--tensor-type '$_'" }) -join " "
                }
            } else {

                Write-Host "No importance matrix for '${repositoryName}': both imatrix runs failed, so ${repositoryName} is quantized without one. Its quantizations are lower quality, and i-quants below IQ4 may abort. Delete the affected GGUFs in ${targetDirectoryPath} and re-run once the cause above is fixed." -ForegroundColor "Red"
            }

            ForEach ($type in $pendingTypes) {

                $quantizedModelPath = Join-Path -Path $targetDirectoryPath -ChildPath "${repositoryName}.${type}.gguf"

                Write-Host "Quantizing ${unquantizedModelPath} to ${quantizedModelPath}..." -ForegroundColor "DarkYellow"

                Invoke-Expression "${llamaCppDirectory}\build\bin\Release\llama-quantize.exe ``
                    $(if (Test-Path -Path $importanceMatrixPath) {"--imatrix '${importanceMatrixPath}'"}) ``
                    $(if (Test-Path -Path $tensorTypeFilePath) {"--tensor-type-file '${tensorTypeFilePath}'"}) ``
                    ${missingImatrixOverrides} ``
                    --tensor-type 'blk\.[0-9]+\.nextn\..*=$($draftTensorType.ToLower())' ``
                    --tensor-type 'mtp\..*=$($draftTensorType.ToLower())' ``
                    '${unquantizedModelPath}' ``
                    '${quantizedModelPath}' ``
                    '${type}'"

                # A failed run leaves a file that passes Test-Path (AGENTS.md).
                if ($LASTEXITCODE -ne 0) {

                    Remove-Item -Path $quantizedModelPath -Force -ErrorAction SilentlyContinue
                    $quantizationFailed = $true

                    Write-Host "Failed to quantize '${repositoryName}' to ${type}: llama-quantize exited with code ${LASTEXITCODE}, see its output above. The intermediate ${unquantizedModelPath} is kept for a re-run once the cause is fixed." -ForegroundColor "Red"
                }
            }
        }
    }

    # We are exclusively removing unquantized models we created.
    # An unquantized model in the repository is left untouched.
    if ((Test-Path -Path $unquantizedModelPath) -and !($unqantizedModelAvailableInSource) -and !$quantizationFailed) {

        Write-Host "Removing intermediate unquantized model ${unquantizedModelPath}..." -ForegroundColor "DarkYellow"
        Remove-Item "${unquantizedModelPath}" -Recurse -Force
    }
}

$stopwatch.Stop()
$durationInSeconds = [Math]::Floor([Decimal]($stopwatch.Elapsed.TotalSeconds))

Write-Host "Successfully finished the quantization in ${durationInSeconds} seconds." -ForegroundColor "Yellow"
