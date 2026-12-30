BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
    $script:EnginePath = Join-Path $RepoRoot 'Invoke-LdoTerraform.ps1'

    # The names of the inputs an action declares, and the text of its runs section.
    function Get-ActionPart {
        param([string]$Action)
        $text = Get-Content -Raw (Join-Path $RepoRoot $Action)
        $inputs, $runs = ($text -split '(?m)^inputs:')[1] -split '(?m)^runs:'
        [pscustomobject]@{
            Text = $text
            Inputs = [regex]::Matches($inputs, '(?m)^  ([a-z][a-z0-9-]*):').ForEach{ $_.Groups[1].Value }
            Runs = $runs
        }
    }

    # Runs a copy of the engine with every helper replaced by a stub, so that nothing is installed,
    # no cloud is called and Terraform never starts. Returns the exit code and what init was given:
    # Init for the last stack, Inits for each stack in turn. Repository is the name of the folder two
    # above the stacks, which the engine takes to be the repository when it names the state.
    function Invoke-StubbedEngine {
        param([string[]]$EngineArgs = @(), [hashtable]$Environment = @{}, [string[]]$Stacks = @('one'))

        $work = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        foreach ($stack in $Stacks) { New-Item -ItemType Directory -Path (Join-Path $work "stacks/$stack") -Force | Out-Null }
        Copy-Item $EnginePath $work

        $ast = [System.Management.Automation.Language.Parser]::ParseFile($EnginePath, [ref]$null, [ref]$null)
        $helpers = $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) |
            ForEach-Object { $_.GetCommandName() } | Where-Object { $_ -match '^\w+-Ldo\w+$' } | Sort-Object -Unique
        $quiet = $helpers | ForEach-Object { "function $_ { }" }
        $stub = @'
function ConvertTo-LdoBoolean { param($Value) "$Value" -eq 'true' }
function ConvertTo-LdoNull { param($Value) if ([string]::IsNullOrWhiteSpace($Value)) { $null } else { $Value } }
function New-LdoSpanId { 'span' }
function Get-LdoTerraformStackFolders { param($CodeRoot, $StacksToRun) $StacksToRun | ForEach-Object { Join-Path $CodeRoot $_ } }
function Write-LdoLog { param($Level, $Message) if ($Level -eq 'ERROR') { [Console]::Error.WriteLine($Message) } }
function Invoke-LdoTerraformInit {
    param($CodePath, [string[]]$InitArgs, [switch]$CreateBackendKey, $StackFolderName, $BackendKeyPrefix, $BackendKeySuffix)
    [pscustomobject]@{
        InitArgs = @($InitArgs)
        CreateBackendKey = [bool]$CreateBackendKey
        Project = $env:GOOGLE_PROJECT
        CloudProject = $env:GOOGLE_CLOUD_PROJECT
        Region = $env:GOOGLE_REGION
    } | ConvertTo-Json -Compress | Add-Content -Path $env:LDO_TEST_INIT_RECORD
}
'@
        Set-Content -Path (Join-Path $work 'Import-LdoHelpers.ps1') -Value (@($quiet) + $stub)

        $record = Join-Path $work 'init.json'
        $saved = @{}
        foreach ($name in @($Environment.Keys) + 'LDO_TEST_INIT_RECORD') { $saved[$name] = [Environment]::GetEnvironmentVariable($name) }
        try {
            foreach ($name in $Environment.Keys) { [Environment]::SetEnvironmentVariable($name, $Environment[$name]) }
            $env:LDO_TEST_INIT_RECORD = $record
            Push-Location $work
            $output = & pwsh -NoLogo -NoProfile -File (Join-Path $work 'Invoke-LdoTerraform.ps1') `
                -TerraformCodeLocation stacks -TerraformStackToRunJson (ConvertTo-Json @($Stacks) -Compress) @EngineArgs 2>&1
            $code = $LASTEXITCODE
        }
        finally {
            Pop-Location
            foreach ($name in $saved.Keys) { [Environment]::SetEnvironmentVariable($name, $saved[$name]) }
        }
        $inits = @(if (Test-Path $record) { Get-Content $record | ForEach-Object { $_ | ConvertFrom-Json } })
        [pscustomobject]@{
            ExitCode = $code
            Output = ($output | Out-String)
            Init = if ($inits.Count -gt 0) { $inits[-1] } else { $null }
            Inits = $inits
            Repository = Split-Path -Path $work -Leaf
        }
    }
}

Describe 'Invoke-LdoTerraform.ps1' {

    It 'exists at the repository root' {
        Test-Path $EnginePath | Should -BeTrue
    }

    It 'parses without syntax errors' {
        $errors = $null
        [System.Management.Automation.Language.Parser]::ParseFile(
            (Resolve-Path $EnginePath), [ref]$null, [ref]$errors) | Out-Null
        $errors | Should -BeNullOrEmpty
    }

    It 'declares the expected run-* parameters' -ForEach @(
        'RunTerraformInit', 'RunTerraformValidate', 'RunTerraformPlan',
        'RunTerraformPlanDestroy', 'RunTerraformApply', 'RunTerraformDestroy',
        'RunTfLint', 'RunTrivy', 'RunConftest', 'RunTfPolicy'
    ) {
        $ast = [System.Management.Automation.Language.Parser]::ParseFile(
            (Resolve-Path $EnginePath), [ref]$null, [ref]$null)
        $names = $ast.ParamBlock.Parameters.Name.VariablePath.UserPath
        $names | Should -Contain $_
    }

    It 'declares the Google Cloud parameters, and none for another cloud' {
        $ast = [System.Management.Automation.Language.Parser]::ParseFile(
            (Resolve-Path $EnginePath), [ref]$null, [ref]$null)
        $names = $ast.ParamBlock.Parameters.Name.VariablePath.UserPath
        foreach ($name in 'GcpProjectId', 'GcpRegion', 'BackendBucket') { $names | Should -Contain $name }
        $names -match 'Aws|BackendRegion|Azure|^Arm|Firewall|Nsp|Lock|Subscription|KeyVault|Storage' | Should -BeNullOrEmpty
    }
}

Describe 'The engine, with the helpers stubbed' {

    It 'adds the state bucket and the state prefix of the stack to the init args' {
        $run = Invoke-StubbedEngine -EngineArgs '-BackendBucket', 'my-state'
        $run.ExitCode | Should -Be 0 -Because $run.Output
        $run.Init.InitArgs | Should -Be @('-reconfigure', '-backend-config=bucket=my-state', "-backend-config=prefix=$($run.Repository)-stacks-one")
    }

    It 'adds only the state prefix to the init args when no bucket is given' {
        $run = Invoke-StubbedEngine
        $run.ExitCode | Should -Be 0 -Because $run.Output
        $run.Init.InitArgs | Should -Be @('-reconfigure', "-backend-config=prefix=$($run.Repository)-stacks-one")
    }

    It 'leaves a bucket that the init args already set' {
        $run = Invoke-StubbedEngine -EngineArgs @(
            '-TerraformInitExtraArgsJson', '["-reconfigure","-backend-config=bucket=theirs"]',
            '-BackendBucket', 'mine')
        $run.ExitCode | Should -Be 0 -Because $run.Output
        $run.Init.InitArgs | Should -Be @('-reconfigure', '-backend-config=bucket=theirs', "-backend-config=prefix=$($run.Repository)-stacks-one")
    }

    It 'leaves a prefix that the init args already set' {
        $run = Invoke-StubbedEngine -EngineArgs @(
            '-TerraformInitExtraArgsJson', '["-reconfigure","-backend-config=prefix=theirs"]',
            '-BackendBucket', 'my-state')
        $run.ExitCode | Should -Be 0 -Because $run.Output
        $run.Init.InitArgs | Should -Be @('-reconfigure', '-backend-config=prefix=theirs', '-backend-config=bucket=my-state')
    }

    It 'adds no state prefix when the state file name is not to be created' {
        $run = Invoke-StubbedEngine -EngineArgs '-TerraformInitCreateBackendStateFileName', 'false'
        $run.ExitCode | Should -Be 0 -Because $run.Output
        $run.Init.InitArgs | Should -Be @('-reconfigure')
    }

    It 'builds the state prefix from the prefix and suffix inputs' {
        $run = Invoke-StubbedEngine -EngineArgs @(
            '-TerraformInitCreateBackendStateFilePrefix', 'My.Repo',
            '-TerraformInitCreateBackendStateFileSuffix', 'blue')
        $run.ExitCode | Should -Be 0 -Because $run.Output
        $run.Init.InitArgs | Should -BeExactly @('-reconfigure', '-backend-config=prefix=my-repo-stacks-one-blue')
    }

    It 'gives each stack its own state prefix' {
        $run = Invoke-StubbedEngine -Stacks '01_net.work', 'two' -EngineArgs '-BackendBucket', 'my-state'
        $run.ExitCode | Should -Be 0 -Because $run.Output
        $run.Inits.Count | Should -Be 2
        $run.Inits[0].InitArgs | Should -Be @('-reconfigure', '-backend-config=bucket=my-state', "-backend-config=prefix=$($run.Repository)-stacks-01-net-work")
        $run.Inits[1].InitArgs | Should -Be @('-reconfigure', '-backend-config=bucket=my-state', "-backend-config=prefix=$($run.Repository)-stacks-two")
    }

    # The gcs backend has a prefix, and neither a key nor a region.
    It 'gives init no backend key or region, and does not ask it to create a key' {
        $run = Invoke-StubbedEngine -EngineArgs '-BackendBucket', 'my-state'
        $run.ExitCode | Should -Be 0 -Because $run.Output
        $run.Init.CreateBackendKey | Should -BeFalse
        $run.Init.InitArgs -like '-backend-config=key=*' | Should -BeNullOrEmpty
        $run.Init.InitArgs -like '-backend-config=region=*' | Should -BeNullOrEmpty
    }

    It 'exports the project as GOOGLE_PROJECT and GOOGLE_CLOUD_PROJECT, and the region as GOOGLE_REGION' {
        $run = Invoke-StubbedEngine -EngineArgs '-GcpProjectId', 'my-project', '-GcpRegion', 'europe-west2' -Environment @{
            GOOGLE_PROJECT = 'from-the-environment'; GOOGLE_CLOUD_PROJECT = 'from-the-environment'; GOOGLE_REGION = 'from-the-environment'
        }
        $run.ExitCode | Should -Be 0 -Because $run.Output
        $run.Init.Project | Should -Be 'my-project'
        $run.Init.CloudProject | Should -Be 'my-project'
        $run.Init.Region | Should -Be 'europe-west2'
    }

    It 'leaves the project and the region of the environment when none is given' {
        $run = Invoke-StubbedEngine -Environment @{
            GOOGLE_PROJECT = 'from-the-environment'; GOOGLE_CLOUD_PROJECT = 'from-the-environment'; GOOGLE_REGION = 'from-the-environment'
        }
        $run.ExitCode | Should -Be 0 -Because $run.Output
        $run.Init.Project | Should -Be 'from-the-environment'
        $run.Init.CloudProject | Should -Be 'from-the-environment'
        $run.Init.Region | Should -Be 'from-the-environment'
    }

    It 'installs a full Terraform version with tenv itself' {
        $bin = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $bin | Out-Null
        $calls = Join-Path $bin 'calls.txt'
        Set-Content -Path (Join-Path $bin 'tenv') -Value "#!/usr/bin/env bash`necho `"`$*`" >> '$calls'`n"
        chmod +x (Join-Path $bin 'tenv')
        $run = Invoke-StubbedEngine -EngineArgs '-TerraformVersion', '1.17.3' -Environment @{ PATH = "$bin$([IO.Path]::PathSeparator)$env:PATH" }
        $run.ExitCode | Should -Be 0 -Because $run.Output
        Get-Content $calls | Should -Be @('tf install 1.17.3', 'tf use 1.17.3')
    }

    It 'leaves a version prefix to the helper' {
        $bin = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $bin | Out-Null
        $calls = Join-Path $bin 'calls.txt'
        Set-Content -Path (Join-Path $bin 'tenv') -Value "#!/usr/bin/env bash`necho `"`$*`" >> '$calls'`n"
        chmod +x (Join-Path $bin 'tenv')
        $run = Invoke-StubbedEngine -EngineArgs '-TerraformVersion', '1.17' -Environment @{ PATH = "$bin$([IO.Path]::PathSeparator)$env:PATH" }
        $run.ExitCode | Should -Be 0 -Because $run.Output
        Test-Path $calls | Should -BeFalse
    }

    It 'stops when tenv cannot install the version' {
        $bin = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $bin | Out-Null
        Set-Content -Path (Join-Path $bin 'tenv') -Value "#!/usr/bin/env bash`nexit 3`n"
        chmod +x (Join-Path $bin 'tenv')
        $run = Invoke-StubbedEngine -EngineArgs '-TerraformVersion', '1.17.3' -Environment @{ PATH = "$bin$([IO.Path]::PathSeparator)$env:PATH" }
        $run.ExitCode | Should -Be 1
        $run.Init | Should -BeNullOrEmpty
    }

    It 'refuses an apply without a plan' {
        $run = Invoke-StubbedEngine -EngineArgs '-RunTerraformPlan', 'false', '-RunTerraformApply', 'true'
        $run.ExitCode | Should -Be 1
        $run.Init | Should -BeNullOrEmpty
    }
}

Describe 'The scripts and the actions that call them' {

    It '<_> parses without syntax errors' -ForEach @('Import-LdoHelpers.ps1', 'policy/Invoke-LdoTerraformPolicy.ps1') {
        $errors = $null
        [System.Management.Automation.Language.Parser]::ParseFile(
            (Join-Path $RepoRoot $_), [ref]$null, [ref]$errors) | Out-Null
        $errors | Should -BeNullOrEmpty
    }

    # An input nobody passes on, or a parameter that is not there or gets nothing, is only seen when it is used.
    It '<Action> uses every input it declares, and passes <Script> every parameter it has and no other' -ForEach @(
        @{ Action = 'action.yaml'; Script = 'Invoke-LdoTerraform.ps1' }
        @{ Action = 'policy/action.yaml'; Script = 'policy/Invoke-LdoTerraformPolicy.ps1' }
    ) {
        $part = Get-ActionPart -Action $Action
        foreach ($name in $part.Inputs) {
            $part.Runs | Should -Match "inputs\.$name(?![\w-])"
        }
        $ast = [System.Management.Automation.Language.Parser]::ParseFile(
            (Join-Path $RepoRoot $Script), [ref]$null, [ref]$null)
        $parameters = $ast.ParamBlock.Parameters.Name.VariablePath.UserPath
        $passed = [regex]::Matches($part.Runs, '(?m)^          -(\w+)\s').ForEach{ $_.Groups[1].Value }
        foreach ($name in $passed) { $parameters | Should -Contain $name }
        foreach ($name in $parameters) { $passed | Should -Contain $name }
    }

    # An input written into a script is run as script, whatever it holds.
    It '<_> puts no input into the text of a script' -ForEach @('action.yaml', 'policy/action.yaml') {
        $part = Get-ActionPart -Action $_
        $scripts = [regex]::Matches($part.Runs, '(?ms)^      run: \|\r?\n(.*?)(?=^    - |\z)').ForEach{ $_.Groups[1].Value }
        $scripts.Count | Should -BeGreaterThan 0
        foreach ($script in $scripts) { $script | Should -Not -Match '\$\{\{' }
    }

    It 'action.yaml has no input for another cloud, and takes no service account keys' {
        $part = Get-ActionPart -Action 'action.yaml'
        $part.Inputs -match 'aws|backend-region|azure|^arm-|firewall|nsp|lock|subscription' | Should -BeNullOrEmpty
        $part.Inputs -match 'credential|key' | Should -BeNullOrEmpty
        $part.Text | Should -Not -Match 'credentials[-_]json|key[-_]file|access-key|session-token'
    }

    It 'action.yaml stops before the sign-in when the provider or the service account is missing' -ForEach @(
        @{ Provider = ''; Account = ''; Code = 1; Says = 'set gcp-workload-identity-provider and gcp-service-account' }
        @{ Provider = ''; Account = 'example@my-project.iam.gserviceaccount.com'; Code = 1; Says = 'set gcp-workload-identity-provider\.' }
        @{ Provider = 'projects/123456789012/locations/global/workloadIdentityPools/example/providers/github'; Account = ''; Code = 1; Says = 'set gcp-service-account\.' }
        @{ Provider = 'projects/123456789012/locations/global/workloadIdentityPools/example/providers/github'; Account = 'example@my-project.iam.gserviceaccount.com'; Code = 0; Says = '^$' }
    ) {
        $part = Get-ActionPart -Action 'action.yaml'
        $step = [regex]::Match($part.Runs, '(?ms)^    - name: Check the sign-in inputs\r?\n(.*?)(?=^    - )').Groups[1].Value
        $step | Should -Match "if: \$\{\{ inputs\.use-gcp-oidc-login == 'true' \}\}"
        $check = Join-Path $TestDrive 'check.ps1'
        Set-Content -Path $check -Value ([regex]::Match($step, '(?ms)^      run: \|\r?\n(.*)').Groups[1].Value)
        $saved = @{}
        $set = @{ LDO_IN_GCP_WORKLOAD_IDENTITY_PROVIDER = $Provider; LDO_IN_GCP_SERVICE_ACCOUNT = $Account }
        foreach ($name in $set.Keys) { $saved[$name] = [Environment]::GetEnvironmentVariable($name) }
        try {
            foreach ($name in $set.Keys) { [Environment]::SetEnvironmentVariable($name, $set[$name]) }
            $output = (& pwsh -NoLogo -NoProfile -File $check 2>&1 | Out-String).Trim()
            $LASTEXITCODE | Should -Be $Code
            $output | Should -Match $Says
        }
        finally {
            foreach ($name in $saved.Keys) { [Environment]::SetEnvironmentVariable($name, $saved[$name]) }
        }
    }

    It 'action.yaml masks the project number in the provider name, and nothing else' -ForEach @(
        @{ Provider = 'projects/123456789012/locations/global/workloadIdentityPools/example/providers/github'; Says = '^::add-mask::123456789012$' }
        @{ Provider = 'workloadIdentityPools/example/providers/projects/123456789012/github'; Says = '^$' }
        @{ Provider = 'projects/my-project/locations/global/workloadIdentityPools/example/providers/github'; Says = '^$' }
    ) {
        $part = Get-ActionPart -Action 'action.yaml'
        $step = [regex]::Match($part.Runs, '(?ms)^    - name: Mask the project number\r?\n(.*?)(?=^    - )').Groups[1].Value
        $step | Should -Match "if: \$\{\{ inputs\.mask-gcp-project-number == 'true' && inputs\.gcp-workload-identity-provider != '' \}\}"
        $mask = Join-Path $TestDrive 'mask.ps1'
        Set-Content -Path $mask -Value ([regex]::Match($step, '(?ms)^      run: \|\r?\n(.*)').Groups[1].Value)
        $saved = [Environment]::GetEnvironmentVariable('LDO_IN_GCP_WORKLOAD_IDENTITY_PROVIDER')
        try {
            [Environment]::SetEnvironmentVariable('LDO_IN_GCP_WORKLOAD_IDENTITY_PROVIDER', $Provider)
            $output = (& pwsh -NoLogo -NoProfile -File $mask 2>&1 | Out-String).Trim()
            $LASTEXITCODE | Should -Be 0
            $output | Should -Match $Says
        }
        finally {
            [Environment]::SetEnvironmentVariable('LDO_IN_GCP_WORKLOAD_IDENTITY_PROVIDER', $saved)
        }
    }

    It 'action.yaml masks the project number before it signs in' {
        $part = Get-ActionPart -Action 'action.yaml'
        $part.Runs.IndexOf('- name: Mask the project number') | Should -BeGreaterThan -1
        $part.Runs.IndexOf('- name: Mask the project number') | Should -BeLessThan $part.Runs.IndexOf('- name: Google Cloud sign-in (OIDC)')
    }

    It 'action.yaml signs in with GitHub OIDC only when use-gcp-oidc-login is true' {
        $part = Get-ActionPart -Action 'action.yaml'
        $step = [regex]::Match($part.Runs, '(?ms)^    - name: Google Cloud sign-in \(OIDC\)\r?\n(.*?)(?=^    - )').Groups[1].Value
        $step | Should -Match "if: \$\{\{ inputs\.use-gcp-oidc-login == 'true' \}\}"
        $step | Should -Match 'uses: google-github-actions/auth@[0-9a-f]{40} # v\d+\.\d+\.\d+'
        $step | Should -Match 'workload_identity_provider: \$\{\{ inputs\.gcp-workload-identity-provider \}\}'
        $step | Should -Match 'service_account: \$\{\{ inputs\.gcp-service-account \}\}'
    }

    It '<_> pins every action it uses by commit' -ForEach @(
        'action.yaml', 'policy/action.yaml', '.github/workflows/ci.yml'
    ) {
        $text = Get-Content -Raw (Join-Path $RepoRoot $_)
        $used = [regex]::Matches($text, '(?m)^\s*-?\s*uses:\s*(\S+)').ForEach{ $_.Groups[1].Value } | Where-Object { $_ -notlike './*' }
        foreach ($action in $used) { $action | Should -Match '@[0-9a-f]{40}$' }
    }

    It 'the README lists every input of action.yaml' {
        $readme = Get-Content -Raw (Join-Path $RepoRoot 'README.md')
        foreach ($name in (Get-ActionPart -Action 'action.yaml').Inputs) {
            $readme | Should -Match ([regex]::Escape("| ``$name`` |"))
        }
    }
}
