[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string] $BaselineArtifactRoot,
    [Parameter(Mandatory = $true)][string] $FinalArtifactRoot,
    [Parameter(Mandatory = $true)][string] $OutputDirectory,
    [ValidateSet('same-version-0.7.4', 'upgrade-0.7.4-to-0.7.5', 'upgrade-0.7.4-to-1.0.0-beta.1')][string] $AcceptanceMode = 'same-version-0.7.4',
    [string] $ExpectedFinalSourceCommit,
    [string] $ExpectedFinalInstallerSha256,
    [string] $ExpectedFinalManifestSha256
)

Set-StrictMode -Version Latest
Add-Type -AssemblyName System.Security.Cryptography.ProtectedData
$ErrorActionPreference = 'Stop'

# Refuse outside the disposable runner before any file/registry operation or cleanup.
if ($env:GITHUB_ACTIONS -cne 'true' -or $env:RUNNER_OS -cne 'Windows' -or $env:RUNNER_ENVIRONMENT -cne 'github-hosted' -or $env:GITHUB_REPOSITORY -cne 'phillip9933/raiun') {
    throw 'github_hosted_windows_required'
}
if (Test-Path -LiteralPath $OutputDirectory) { throw 'output_directory_already_exists' }
$isBetaUpgrade = $AcceptanceMode -ceq 'upgrade-0.7.4-to-1.0.0-beta.1'
$isUpgrade = $isBetaUpgrade -or $AcceptanceMode -ceq 'upgrade-0.7.4-to-0.7.5'
$upgradeVersion = if ($isBetaUpgrade) { '1.0.0-beta.1' } else { '0.7.5' }
if ($isBetaUpgrade -and $ExpectedFinalSourceCommit -cne '4e3c590f766725fdd8d5934d6f31b137ee43d2df') {
    throw 'unexpected_beta_source'
}
if ($isUpgrade) {
    if ($ExpectedFinalSourceCommit -notmatch '^[0-9a-f]{40,64}$' -or
        $ExpectedFinalInstallerSha256 -notmatch '^[0-9a-fA-F]{64}$' -or
        $ExpectedFinalManifestSha256 -notmatch '^[0-9a-fA-F]{64}$') {
        throw 'final_artifact_binding_required'
    }
    if ($ExpectedFinalSourceCommit -ceq '26ccf130b3274d1f3ae9661b62bc19cb7cfd33b4') {
        throw 'final_source_must_advance_baseline'
    }
}

# CI fixture only: new objects use this process token's default owner.
# Use its existing user SID without changing identity, groups, privileges or ACLs.
# https://learn.microsoft.com/en-us/windows/win32/secauthz/owner-of-a-new-object
Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Security.Principal;

public sealed class RaiunAcceptanceTokenOwnerScope : IDisposable
{
    private const uint TOKEN_QUERY = 0x0008;
    private const uint TOKEN_ADJUST_DEFAULT = 0x0080;
    private const int ERROR_INSUFFICIENT_BUFFER = 122;
    private const int TokenUser = 1;
    private const int TokenOwner = 4;
    private IntPtr token = IntPtr.Zero;
    private SecurityIdentifier originalOwner;
    private SecurityIdentifier userSid;
    private bool changed;
    private bool disposed;

    public bool OriginalOwnerMatchesUser { get; private set; }
    public bool EffectiveOwnerMatchesUser { get; private set; }
    public bool RestoredToOriginalOwner { get; private set; }

    [DllImport("kernel32.dll")]
    private static extern IntPtr GetCurrentProcess();

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CloseHandle(IntPtr handle);

    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern bool OpenProcessToken(IntPtr process, uint access, out IntPtr tokenHandle);

    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern bool GetTokenInformation(IntPtr tokenHandle, int informationClass,
        IntPtr information, uint informationLength, out uint returnLength);

    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern bool SetTokenInformation(IntPtr tokenHandle, int informationClass,
        IntPtr information, uint informationLength);

    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern uint GetLengthSid(IntPtr sid);

    public RaiunAcceptanceTokenOwnerScope()
    {
        if (!OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY | TOKEN_ADJUST_DEFAULT, out token))
            throw new Win32Exception(Marshal.GetLastWin32Error());
        try
        {
            userSid = ReadSid(TokenUser);
            originalOwner = ReadSid(TokenOwner);
            OriginalOwnerMatchesUser = originalOwner.Equals(userSid);
            if (!OriginalOwnerMatchesUser)
            {
                SetOwner(userSid);
                changed = true;
            }
            EffectiveOwnerMatchesUser = ReadSid(TokenOwner).Equals(userSid);
            if (!EffectiveOwnerMatchesUser)
                throw new InvalidOperationException("Current process token owner verification failed.");
        }
        catch
        {
            try { if (changed) SetOwner(originalOwner); }
            finally { CloseToken(); }
            throw;
        }
    }

    private SecurityIdentifier ReadSid(int informationClass)
    {
        uint needed;
        GetTokenInformation(token, informationClass, IntPtr.Zero, 0, out needed);
        int error = Marshal.GetLastWin32Error();
        if (needed == 0 || error != ERROR_INSUFFICIENT_BUFFER)
            throw new Win32Exception(error);
        IntPtr buffer = Marshal.AllocHGlobal(checked((int)needed));
        try
        {
            if (!GetTokenInformation(token, informationClass, buffer, needed, out needed))
                throw new Win32Exception(Marshal.GetLastWin32Error());
            IntPtr sidPointer = Marshal.ReadIntPtr(buffer);
            if (sidPointer == IntPtr.Zero)
                throw new InvalidOperationException("Token SID is unavailable.");
            uint sidLength = GetLengthSid(sidPointer);
            if (sidLength == 0)
                throw new InvalidOperationException("Token SID is unavailable.");
            byte[] sidBytes = new byte[sidLength];
            Marshal.Copy(sidPointer, sidBytes, 0, checked((int)sidLength));
            return new SecurityIdentifier(sidBytes, 0);
        }
        finally { Marshal.FreeHGlobal(buffer); }
    }

    private void SetOwner(SecurityIdentifier owner)
    {
        byte[] sidBytes = new byte[owner.BinaryLength];
        owner.GetBinaryForm(sidBytes, 0);
        IntPtr sidPointer = Marshal.AllocHGlobal(sidBytes.Length);
        IntPtr ownerInfo = Marshal.AllocHGlobal(IntPtr.Size);
        try
        {
            Marshal.Copy(sidBytes, 0, sidPointer, sidBytes.Length);
            Marshal.WriteIntPtr(ownerInfo, sidPointer);
            if (!SetTokenInformation(token, TokenOwner, ownerInfo, (uint)IntPtr.Size))
                throw new Win32Exception(Marshal.GetLastWin32Error());
        }
        finally
        {
            Marshal.FreeHGlobal(ownerInfo);
            Marshal.FreeHGlobal(sidPointer);
        }
    }

    public void Dispose()
    {
        if (disposed) return;
        try
        {
            if (changed) SetOwner(originalOwner);
            RestoredToOriginalOwner = ReadSid(TokenOwner).Equals(originalOwner);
            if (!RestoredToOriginalOwner)
                throw new InvalidOperationException("Original process token owner restoration failed.");
        }
        finally
        {
            CloseToken();
            disposed = true;
        }
    }

    private void CloseToken()
    {
        if (token != IntPtr.Zero)
        {
            CloseHandle(token);
            token = IntPtr.Zero;
        }
    }
}
'@

$script:events = [System.Collections.Generic.List[object]]::new()
$script:phase = 'preflight'
$script:failure = $null
$script:lastControlFailure = $null
$script:controlFailureBeforeCleanup = $null
$script:initializingReplies = 0
$script:agent = $null
$script:agentPath = $null
$script:baseline = $null
$script:final = $null
$script:installRoot = $null
$script:settingsPath = $null
$script:documentPath = $null
$script:canaryPath = $null
$script:retentionPaths = @()
$script:canaryEntropy = $null
$script:canaryPlainHash = $null
$script:baselineInstallExit = $null
$script:busyInstallExit = $null
$script:finalInstallExit = $null
$script:baselineAgentExit = $null
$script:finalAgentExit = $null
$script:baselineFiles = $null
$script:finalFiles = $null
$script:startupAppData = $env:APPDATA
$script:startupLocalAppData = $env:LOCALAPPDATA
$script:sidHash = $null
$script:tokenFacts = $null
$script:tokenOwnerScope = $null
$script:tokenOwnerFacts = $null
$script:result = 'failed'

function Add-Event([string] $Name, [string] $Result, [hashtable] $Details = @{}) {
    $item = [ordered]@{ utc = [DateTime]::UtcNow.ToString('o'); phase = $Name; result = $Result }
    foreach ($key in $Details.Keys) { $item[$key] = $Details[$key] }
    $row = [pscustomobject]$item
    $script:events.Add($row)
    if (Test-Path -LiteralPath $OutputDirectory) {
        $line = ConvertTo-Json -InputObject $row -Compress -Depth 6
        [IO.File]::AppendAllText((Join-Path $OutputDirectory 'acceptance.log'), $line + "`n", [Text.UTF8Encoding]::new($false))
    }
}

function Hash-Bytes([byte[]] $Bytes) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return ([BitConverter]::ToString($sha.ComputeHash($Bytes))).Replace('-', '').ToLowerInvariant() }
    finally { $sha.Dispose() }
}

function Pin-File([string] $Path) {
    $file = Get-Item -LiteralPath $Path -ErrorAction Stop
    return [pscustomobject]@{ length = [long]$file.Length; sha256 = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash.ToLowerInvariant() }
}

function Read-Candidate([string] $Root, [string] $ExpectedSourceCommit, [string] $ExpectedVersion,
    [string] $ExpectedInstallerSha256, [string] $ExpectedManifestSha256) {
    $manifests = @(Get-ChildItem -LiteralPath $Root -Filter '*.manifest.json' -File -Recurse)
    $setups = @(Get-ChildItem -LiteralPath $Root -Filter '*-setup.exe' -File -Recurse)
    $archives = @(Get-ChildItem -LiteralPath $Root -Filter '*.nsis.zip' -File -Recurse)
    if ($manifests.Count -ne 1 -or $setups.Count -ne 1 -or $archives.Count -ne 1) { throw 'artifact_layout_mismatch' }
    $manifestPin = Pin-File $manifests[0].FullName
    if (-not [string]::IsNullOrWhiteSpace($ExpectedManifestSha256) -and
        $manifestPin.sha256 -cne $ExpectedManifestSha256.ToLowerInvariant()) { throw 'artifact_manifest_hash_mismatch' }
    $manifest = Get-Content -LiteralPath $manifests[0].FullName -Raw | ConvertFrom-Json
    if ($manifest.format -cne 'raiun-windows-installer-v1' -or $manifest.target -cne 'x86_64-pc-windows-msvc' -or
        $manifest.sourceCommit -cne $ExpectedSourceCommit -or $manifest.sourceDirty -ne $false -or $manifest.signed -ne $false -or
        $manifest.updaterArtifact.version -cne $ExpectedVersion -or
        $manifest.updaterArtifact.target -cne 'windows-x86_64-nsis' -or
        $manifest.updaterArtifact.signatureStatus -cne 'not_signed' -or
        $null -ne $manifest.versionOverride) { throw 'manifest_source_or_version_mismatch' }
    $setup = Pin-File $setups[0].FullName
    $archive = Pin-File $archives[0].FullName
    $admitted = switch ($ExpectedSourceCommit) {
        '1c60b4e6d7084ff5c3ba3f96b547d028e4c171cc' { @('23c110a798abf8f4d844f047d29c729216e01bc8018eb15f61291ea5117fad6e', 'bde4244d54643f4af0e14a59637cb162bcf17e730e4b6bbefa0e9dc7d66128aa') }
        '26ccf130b3274d1f3ae9661b62bc19cb7cfd33b4' { @('389ee3fda30501d24c134713881beedbb91a6119d2e0e2b84885dcf876803231', 'bba0ec952d5e1bb1aac08ba5fe03288e931b4620f8fb99a98c0f53d74bd19b29') }
        default { $null }
    }
    if ($null -ne $admitted -and ($setup.sha256 -cne $admitted[0] -or $archive.sha256 -cne $admitted[1])) { throw 'unadmitted_candidate_hash' }
    if ([string]::IsNullOrWhiteSpace($ExpectedInstallerSha256)) {
        if ($null -eq $admitted) { throw 'unadmitted_candidate_source' }
        $ExpectedInstallerSha256 = $admitted[0]
    }
    if ($setup.sha256 -cne $ExpectedInstallerSha256.ToLowerInvariant()) { throw 'expected_installer_hash_mismatch' }
    if ($setups[0].Name -cne $manifest.installer.name -or $setup.length -ne [long]$manifest.installer.length -or
        $setup.sha256 -cne [string]$manifest.installer.sha256 -or
        $archive.length -ne [long]$manifest.updaterArtifact.length -or
        $archive.sha256 -cne [string]$manifest.updaterArtifact.sha256) { throw 'artifact_hash_mismatch' }
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip = [IO.Compression.ZipFile]::OpenRead($archives[0].FullName)
    try {
        $entries = @($zip.Entries)
        if ($entries.Count -ne 1 -or $entries[0].Name -cne $setups[0].Name -or $entries[0].Length -ne $setup.length) { throw 'updater_archive_layout_mismatch' }
        $stream = $entries[0].Open()
        try {
            $sha = [Security.Cryptography.SHA256]::Create()
            try { $innerHash = ([BitConverter]::ToString($sha.ComputeHash($stream))).Replace('-', '').ToLowerInvariant() }
            finally { $sha.Dispose() }
        } finally { $stream.Dispose() }
        if ($innerHash -cne $setup.sha256) { throw 'updater_archive_setup_mismatch' }
    } finally { $zip.Dispose() }
    $payloads = @($manifest.payloads)
    $shell = $manifest.applicationShell.bundledExpected
    if ($payloads.Count -ne 2 -or @($payloads | Where-Object name -CEQ 'raiun-agent.exe').Count -ne 1 -or
        @($payloads | Where-Object name -CEQ 'raiun.exe').Count -ne 1 -or $shell.bundleType -cne 'nsis' -or $shell.target -cne 'x64') {
        throw 'manifest_payload_layout_mismatch'
    }
    return [pscustomobject]@{
        sourceCommit = $ExpectedSourceCommit
        version = [string]$manifest.updaterArtifact.version
        installerPath = $setups[0].FullName
        installerSha256 = $setup.sha256
        manifestSha256 = (Get-FileHash -LiteralPath $manifests[0].FullName -Algorithm SHA256).Hash.ToLowerInvariant()
        archiveSha256 = $archive.sha256
        payloads = $payloads
        shell = $shell
    }
}

function Check-InstalledFiles($Candidate) {
    $rows = [System.Collections.Generic.List[object]]::new()
    $expect = @(@{ name = 'raiun-desktop-shell.exe'; length = $Candidate.shell.length; sha256 = $Candidate.shell.sha256 }) + @($Candidate.payloads)
    foreach ($entry in $expect) {
        $script:phase = 'installed_payload_' + ([string]$entry.name).Replace('.exe', '')
        $path = Join-Path $script:installRoot ([string]$entry.name)
        $pin = Pin-File $path
        if ($pin.length -ne [long]$entry.length -or $pin.sha256 -cne [string]$entry.sha256) { throw 'installed_payload_hash_mismatch' }
        $rows.Add([pscustomobject]@{ name = [string]$entry.name; length = $pin.length; sha256 = $pin.sha256 })
    }
    return ,$rows.ToArray()
}

function Run-Process([string] $Path, [string[]] $Arguments, [int] $TimeoutMs) {
    $info = [Diagnostics.ProcessStartInfo]::new()
    $info.FileName = $Path
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    foreach ($argument in $Arguments) { $info.ArgumentList.Add($argument) }
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $info
    if (-not $process.Start()) { throw 'process_start_failed' }
    $stdout = $process.StandardOutput.ReadToEndAsync()
    $stderr = $process.StandardError.ReadToEndAsync()
    if (-not $process.WaitForExit($TimeoutMs)) { throw 'process_wait_timeout' }
    $process.Refresh()
    if ($null -eq $process.ExitCode) { throw 'process_exit_code_missing' }
    $code = [int]$process.ExitCode
    $outBytes = [Text.Encoding]::UTF8.GetByteCount($stdout.GetAwaiter().GetResult())
    $errBytes = [Text.Encoding]::UTF8.GetByteCount($stderr.GetAwaiter().GetResult())
    $process.Dispose()
    return [pscustomobject]@{ exitCode = $code; stdoutBytes = $outBytes; stderrBytes = $errBytes }
}

function Start-Agent([string] $AgentPath) {
    $info = [Diagnostics.ProcessStartInfo]::new()
    $info.FileName = $AgentPath
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardInput = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $info.ArgumentList.Add('serve')
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $info
    if (-not $process.Start()) { throw 'agent_start_failed' }
    $script:agent = $process
    $script:agentPath = $AgentPath
    $script:agentOutTask = $process.StandardOutput.ReadToEndAsync()
    $script:agentErrTask = $process.StandardError.ReadToEndAsync()
}

function Get-ControlFailureInfo([string] $Action, [string] $Text, [int] $ExitCode, [bool] $JsonParsed, $ResponseOk) {
    $message = ([string]$Text).Trim()
    if ($message.StartsWith('Raiun: ', [StringComparison]::Ordinal)) { $message = $message.Substring(7).Trim() }
    $known = @{
        'Account changes are unavailable' = 'Account changes are unavailable'
        'Account state is unavailable' = 'Account state is unavailable'
        'Account storage is unavailable' = 'Account storage is unavailable'
        'Could not allocate an account ID' = 'Could not allocate an account ID'
        'Could not save the account registry' = 'Could not save the account registry'
        'Invalid new profile id' = 'Invalid new profile id'
        'Profile limit reached' = 'Profile limit reached'
        'Profile label must contain 1 to 256 non-control bytes' = 'Profile label must contain 1 to 256 non-control bytes'
        'Add the Windows account first, then sign in and choose its drive folder' = 'Add the Windows account first, then sign in and choose its drive folder'
        'Invalid control request' = 'Invalid control request'
        'Raiun agent is not running for this Windows user' = 'Raiun agent is not running for this Windows user'
        'Could not send control request' = 'Could not send control request'
        'Could not read the agent response' = 'Could not read the agent response'
        'Agent response exceeded the control limit' = 'Agent response exceeded the control limit'
        'Agent response is not UTF-8' = 'Agent response is not UTF-8'
    }
    $info = [ordered]@{
        action = if (@('status','accounts','account_add','shutdown','pair_update') -ccontains $Action) { $Action } else { 'other' }
        childExitCode = $ExitCode
        responseJsonParsed = $JsonParsed
        responseOk = $ResponseOk
    }
    if ($known.ContainsKey($message)) {
        $info.errorCategory = 'public_static'
        $info.publicStaticError = $known[$message]
    } else {
        $lower = $message.ToLowerInvariant()
        $category = if ($lower -match 'access|permission|denied') { 'access' }
            elseif ($lower -match 'owner|dacl|acl') { 'owner_acl' }
            elseif ($lower -match 'pipe|connect|send|read the agent response') { 'pipe' }
            elseif ($lower -match 'argument|request|json|utf-8') { 'cli_argument_or_protocol' }
            elseif ($lower -match 'label') { 'label' }
            elseif ($lower -match 'registry|profile|account storage') { 'registry_or_profile' }
            elseif ([string]::IsNullOrEmpty($message)) { 'no_error_text' }
            else { 'unclassified' }
        $info.errorCategory = $category
        if (-not [string]::IsNullOrEmpty($message)) { $info.errorSha256 = Hash-Bytes ([Text.Encoding]::UTF8.GetBytes($message)) }
    }
    return $info
}

function Invoke-Control([string] $AgentPath, [System.Collections.IDictionary] $Request) {
    $json = ConvertTo-Json -InputObject $Request -Compress -Depth 8
    $info = [Diagnostics.ProcessStartInfo]::new()
    $info.FileName = $AgentPath
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $info.ArgumentList.Add('request')
    $info.ArgumentList.Add($json)
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $info
    if (-not $process.Start()) { throw 'agent_request_start_failed' }
    $outTask = $process.StandardOutput.ReadToEndAsync()
    $errTask = $process.StandardError.ReadToEndAsync()
    if (-not $process.WaitForExit(15000)) { throw 'agent_request_timeout' }
    $process.Refresh()
    if ($null -eq $process.ExitCode) { throw 'agent_request_exit_code_missing' }
    $exitCode = [int]$process.ExitCode
    $raw = $outTask.GetAwaiter().GetResult()
    $stderr = $errTask.GetAwaiter().GetResult()
    $process.Dispose()
    $action = if ($Request.Contains('action')) { [string]$Request['action'] } else { 'other' }
    if ($exitCode -ne 0) {
        $script:lastControlFailure = Get-ControlFailureInfo -Action $action -Text $stderr -ExitCode $exitCode -JsonParsed $false -ResponseOk $null
        throw 'agent_request_nonzero_exit'
    }
    try { $response = $raw | ConvertFrom-Json } catch {
        $script:lastControlFailure = Get-ControlFailureInfo -Action $action -Text 'Invalid control response JSON' -ExitCode $exitCode -JsonParsed $false -ResponseOk $null
        throw 'agent_response_invalid_json'
    }
    if ($response.ok -ne $true) {
        $script:lastControlFailure = Get-ControlFailureInfo -Action $action -Text ([string]$response.error) -ExitCode $exitCode -JsonParsed $true -ResponseOk $false
    }
    return $response
}

function Stop-Agent {
    if ($null -eq $script:agent) { return $null }
    $reply = Invoke-Control -AgentPath $script:agentPath -Request ([ordered]@{ action = 'shutdown' })
    if ($reply.ok -ne $true -or $reply.data.stopping -ne $true) { throw 'agent_shutdown_rpc_refused' }
    if (-not $script:agent.WaitForExit(20000)) { throw 'agent_shutdown_timeout' }
    $script:agent.Refresh()
    if ($null -eq $script:agent.ExitCode) { throw 'agent_shutdown_exit_code_missing' }
    $code = [int]$script:agent.ExitCode
    if ($code -ne 0) { throw 'agent_shutdown_nonzero_exit' }
    $script:agent.Dispose()
    $script:agent = $null
    $script:agentPath = $null
    return $code
}

function Check-OfflineStatus($Reply, [bool] $RequireFolderSettings = $false) {
    if ($Reply.ok -ne $true) { throw 'agent_status_refused' }
    $data = $Reply.data
    if ($data.connected -ne $false -or $data.offline -ne $false -or $data.mounted -ne $false -or
        $null -ne $data.server -or $null -ne $data.client_id -or $null -ne $data.cloud_root) { throw 'unexpected_account_or_mount_state' }
    $folderSettingsSupported = $false
    $folderSettingsProperty = $data.PSObject.Properties['folder_settings_supported']
    if ($null -ne $folderSettingsProperty) { $folderSettingsSupported = [bool]$folderSettingsProperty.Value }
    if ($RequireFolderSettings -and -not $folderSettingsSupported) { throw 'folder_settings_capability_missing' }
    return [pscustomobject]@{
        connected = [bool]$data.connected
        offline = [bool]$data.offline
        mounted = [bool]$data.mounted
        hasServer = ($null -ne $data.server)
        hasClientId = ($null -ne $data.client_id)
        hasCloudRoot = ($null -ne $data.cloud_root)
        folderSettingsSupported = $folderSettingsSupported
        authGeneration = [long]$data.auth_generation
    }
}

function Get-AccountSnapshot([string] $AgentPath) {
    $reply = Invoke-Control -AgentPath $AgentPath -Request ([ordered]@{ action = 'accounts' })
    if ($reply.ok -ne $true) { throw 'account_inventory_refused' }
    $items = @($reply.data.items)
    foreach ($item in $items) {
        if ([string]::IsNullOrWhiteSpace([string]$item.id)) { throw 'invalid_account_inventory_id' }
        $null = Check-OfflineStatus ([pscustomobject]@{ ok = $true; data = $item.status })
    }
    $ids = @($items | ForEach-Object { [string]$_.id } | Sort-Object -CaseSensitive)
    if (@($ids | Select-Object -Unique).Count -ne $ids.Count) { throw 'duplicate_account_inventory_id' }
    $canonical = ConvertTo-Json -InputObject ([ordered]@{ ids = $ids; selected = [string]$reply.data.selected }) -Compress -Depth 4
    return [pscustomobject]@{ count = $ids.Count; ids = $ids; fingerprint = Hash-Bytes ([Text.Encoding]::UTF8.GetBytes($canonical)); noConnectedProfiles = $true; noMountedProfiles = $true }
}

function Check-InstallRegistration([string] $ExpectedVersion) {
    $uninstall = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall'
    $matches = @()
    if (Test-Path -LiteralPath $uninstall) {
        foreach ($key in @(Get-ChildItem -LiteralPath $uninstall)) {
            $value = Get-ItemProperty -LiteralPath $key.PSPath
            $displayName = $value.PSObject.Properties['DisplayName']
            if ($null -ne $displayName -and [string]$displayName.Value -ceq 'Raiun Desktop') { $matches += $value }
        }
    }
    if ($matches.Count -ne 1 -or [string]$matches[0].DisplayVersion -cne $ExpectedVersion) { throw 'installed_app_registration_mismatch' }
    $location = ([string]$matches[0].InstallLocation).Trim('"').TrimEnd('\')
    if (-not [string]::Equals($location, $script:installRoot.TrimEnd('\'), [StringComparison]::OrdinalIgnoreCase)) { throw 'install_location_mismatch' }
    return [pscustomobject]@{ entries = $matches.Count; version = [string]$matches[0].DisplayVersion; currentUser = $true }
}

function Check-StartMenuShortcut {
    $programs = [Environment]::GetFolderPath([Environment+SpecialFolder]::Programs)
    $folder = Join-Path $programs 'Raiun'
    $expected = Join-Path $script:installRoot 'raiun-desktop-shell.exe'
    $shell = New-Object -ComObject WScript.Shell
    try {
        $count = 0
        if (Test-Path -LiteralPath $folder) {
            foreach ($link in @(Get-ChildItem -LiteralPath $folder -Filter '*.lnk' -File -Recurse)) {
                if ([string]::Equals($shell.CreateShortcut($link.FullName).TargetPath.Trim('"'), $expected, [StringComparison]::OrdinalIgnoreCase)) { $count++ }
            }
        }
    } finally { [Runtime.InteropServices.Marshal]::FinalReleaseComObject($shell) | Out-Null }
    if ($count -lt 1) { throw 'start_menu_shortcut_missing' }
    return $count
}

function Check-DataRetention {
    foreach ($entry in $script:retentionPaths) {
        $script:phase = 'retention_' + [string]$entry.name + '_existence_check'
        if (-not (Test-Path -LiteralPath $entry.path -PathType Leaf)) { throw 'synthetic_data_missing' }
        $script:phase = 'retention_' + [string]$entry.name + '_metadata_read'
        $pin = Pin-File $entry.path
        $script:phase = 'retention_' + [string]$entry.name + '_hash_compare'
        if ($pin.sha256 -cne $entry.expected.sha256 -or $pin.length -ne $entry.expected.length) { throw 'synthetic_data_changed' }
    }
    $script:phase = 'retention_dpapi_unprotect'
    $plain = [Security.Cryptography.ProtectedData]::Unprotect([IO.File]::ReadAllBytes($script:canaryPath), $script:canaryEntropy,
        [Security.Cryptography.DataProtectionScope]::CurrentUser)
    if ((Hash-Bytes $plain) -cne $script:canaryPlainHash) { throw 'dpapi_current_user_decrypt_failed' }
    $files = @($script:retentionPaths | ForEach-Object { [pscustomobject]@{ name = $_.name; length = $_.expected.length; sha256 = $_.expected.sha256 } })
    return [pscustomobject]@{ files = $files; dpapiCurrentUserDecryptSucceeded = $true }
}

$script:baselineStatus = $null
$script:finalStatus = $null
$script:invalidPairRejected = $false
$script:registration = [ordered]@{ baseline = $null; final = $null }
$script:shortcutCounts = [ordered]@{ baseline = $null; final = $null }
$script:retained = $null
$script:baselineProfileMetadata = $null
$script:finalProfileMetadata = $null

try {
    New-Item -ItemType Directory -Path $OutputDirectory | Out-Null
    $script:phase = 'runner_default_owner_scope'
    $script:tokenOwnerScope = [RaiunAcceptanceTokenOwnerScope]::new()
    $script:tokenOwnerFacts = [ordered]@{
        originalOwnerMatchesUser = $script:tokenOwnerScope.OriginalOwnerMatchesUser
        effectiveOwnerMatchesUser = $script:tokenOwnerScope.EffectiveOwnerMatchesUser
        restoredToOriginalOwner = $null
    }
    Add-Event 'runner_default_owner_scope' 'passed' @{ originalOwnerMatchesUser = $script:tokenOwnerFacts.originalOwnerMatchesUser; effectiveOwnerMatchesUser = $script:tokenOwnerFacts.effectiveOwnerMatchesUser }
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $script:sidHash = Hash-Bytes ([Text.Encoding]::UTF8.GetBytes($sid))
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = [Security.Principal.WindowsPrincipal]::new($identity)
    $script:tokenFacts = [ordered]@{
        ownerMatchesUser = ($identity.Owner.Value -ceq $identity.User.Value)
        administratorRole = $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
        sessionId = [int](Get-Process -Id $PID).SessionId
        userInteractive = [bool][Environment]::UserInteractive
    }
    Add-Event 'runner_token_context' 'diagnostic' $script:tokenFacts
    $script:phase = 'artifact_manifest_validation'
    if ($isUpgrade) {
        $script:baseline = Read-Candidate -Root $BaselineArtifactRoot `
            -ExpectedSourceCommit '26ccf130b3274d1f3ae9661b62bc19cb7cfd33b4' -ExpectedVersion '0.7.4' `
            -ExpectedInstallerSha256 '389ee3fda30501d24c134713881beedbb91a6119d2e0e2b84885dcf876803231' -ExpectedManifestSha256 ''
        $script:final = Read-Candidate -Root $FinalArtifactRoot `
            -ExpectedSourceCommit $ExpectedFinalSourceCommit -ExpectedVersion $upgradeVersion `
            -ExpectedInstallerSha256 $ExpectedFinalInstallerSha256 -ExpectedManifestSha256 $ExpectedFinalManifestSha256
    } else {
        $script:baseline = Read-Candidate -Root $BaselineArtifactRoot `
            -ExpectedSourceCommit '1c60b4e6d7084ff5c3ba3f96b547d028e4c171cc' -ExpectedVersion '0.7.4' `
            -ExpectedInstallerSha256 '' -ExpectedManifestSha256 ''
        $script:final = Read-Candidate -Root $FinalArtifactRoot `
            -ExpectedSourceCommit '26ccf130b3274d1f3ae9661b62bc19cb7cfd33b4' -ExpectedVersion '0.7.4' `
            -ExpectedInstallerSha256 '' -ExpectedManifestSha256 ''
    }
    Add-Event 'artifact_manifest_validation' 'passed' @{ baselineInstallerSha256 = $script:baseline.installerSha256; finalInstallerSha256 = $script:final.installerSha256 }

    $testRoot = Join-Path $env:RUNNER_TEMP ('raiun-074-acceptance-' + [guid]::NewGuid().ToString('N'))
    $script:installRoot = Join-Path $testRoot 'install'
    if ($script:installRoot.Contains(' ') -or $script:installRoot.Contains('"')) { throw 'nsis_install_path_contains_spaces' }
    $dataRoot = Join-Path $testRoot 'profile'
    New-Item -ItemType Directory -Path $dataRoot | Out-Null
    $realRoaming = [Environment]::GetFolderPath([Environment+SpecialFolder]::ApplicationData)
    $realLocal = [Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData)
    $env:APPDATA = Join-Path $dataRoot 'Roaming'
    $env:LOCALAPPDATA = Join-Path $dataRoot 'Local'
    New-Item -ItemType Directory -Path $env:APPDATA,$env:LOCALAPPDATA | Out-Null
    $isolatedRoaming = Join-Path $env:APPDATA 'org.raiun.desktop'
    $isolatedLocal = Join-Path $env:LOCALAPPDATA 'Raiun-acceptance'
    $realRoaming = Join-Path $realRoaming 'org.raiun.desktop'
    $realLocal = Join-Path $realLocal 'Raiun-acceptance'
    New-Item -ItemType Directory -Path $isolatedRoaming,$isolatedLocal,$realRoaming,$realLocal -Force | Out-Null
    $script:settingsPath = Join-Path $isolatedRoaming 'desktop-updater.json'
    $script:documentPath = Join-Path $isolatedLocal 'synthetic-document.txt'
    $script:canaryPath = Join-Path $isolatedLocal 'dpapi-canary.bin'
    $actualSettingsPath = Join-Path $realRoaming 'desktop-updater.json'
    $actualDocumentPath = Join-Path $realLocal ('acceptance-document-' + [guid]::NewGuid().ToString('N') + '.txt')
    $actualCanaryPath = Join-Path $realLocal ('acceptance-dpapi-' + [guid]::NewGuid().ToString('N') + '.bin')
    if (Test-Path -LiteralPath $actualSettingsPath) { throw 'hosted_runner_profile_not_clean' }
    $settings = [ordered]@{ automatic_checks = $false; channel = 'beta'; dismissed_tag = $null; last_check_unix = $null }
    $settingsJson = ConvertTo-Json -InputObject $settings -Compress
    [IO.File]::WriteAllText($script:settingsPath, $settingsJson, [Text.UTF8Encoding]::new($false))
    [IO.File]::WriteAllText($actualSettingsPath, $settingsJson, [Text.UTF8Encoding]::new($false))
    [IO.File]::WriteAllText($script:documentPath, 'Synthetic Raiun acceptance document.', [Text.UTF8Encoding]::new($false))
    [IO.File]::WriteAllText($actualDocumentPath, 'Synthetic Raiun known-folder document.', [Text.UTF8Encoding]::new($false))
    $script:canaryEntropy = [Text.Encoding]::UTF8.GetBytes('raiun-hosted-installed-package-acceptance-v1')
    $canaryPlain = [Text.Encoding]::UTF8.GetBytes('synthetic-dpapi-' + [guid]::NewGuid().ToString('N'))
    $script:canaryPlainHash = Hash-Bytes $canaryPlain
    $cipher = [Security.Cryptography.ProtectedData]::Protect($canaryPlain, $script:canaryEntropy, [Security.Cryptography.DataProtectionScope]::CurrentUser)
    [IO.File]::WriteAllBytes($script:canaryPath, $cipher)
    [IO.File]::WriteAllBytes($actualCanaryPath, $cipher)
    $script:retentionPaths = @(
        @{ name = 'isolated_updater_settings'; path = $script:settingsPath; expected = Pin-File $script:settingsPath },
        @{ name = 'knownfolder_updater_settings'; path = $actualSettingsPath; expected = Pin-File $actualSettingsPath },
        @{ name = 'isolated_document'; path = $script:documentPath; expected = Pin-File $script:documentPath },
        @{ name = 'isolated_dpapi'; path = $script:canaryPath; expected = Pin-File $script:canaryPath },
        @{ name = 'knownfolder_document'; path = $actualDocumentPath; expected = Pin-File $actualDocumentPath },
        @{ name = 'knownfolder_dpapi'; path = $actualCanaryPath; expected = Pin-File $actualCanaryPath }
    )
    Add-Event 'synthetic_profile_seeded' 'passed' @{ protectedFileCount = $script:retentionPaths.Count; dpapiCiphertextSha256 = (Pin-File $script:canaryPath).sha256 }

    $script:phase = 'baseline_install'
    $baselineResult = Run-Process -Path $script:baseline.installerPath -Arguments @('/S', "/D=$script:installRoot") -TimeoutMs 180000
    $script:baselineInstallExit = $baselineResult.exitCode
    if ($script:baselineInstallExit -ne 0) { throw 'baseline_installer_failed' }
    $script:baselineFiles = Check-InstalledFiles $script:baseline
    $script:registration.baseline = Check-InstallRegistration $script:baseline.version
    $script:shortcutCounts.baseline = Check-StartMenuShortcut
    Add-Event 'baseline_install' 'passed' @{ exitCode = $script:baselineInstallExit; installedPayloadCount = $script:baselineFiles.Count; uninstallEntryCount = $script:registration.baseline.entries; startMenuShortcuts = $script:shortcutCounts.baseline }

    $baselineAgent = Join-Path $script:installRoot 'raiun-agent.exe'
    $script:phase = 'baseline_agent_process_start'
    Start-Agent $baselineAgent
    Add-Event 'baseline_agent_process_start' 'passed'
    $script:phase = 'baseline_agent_status_request'
    $baselineReply = $null
    $until = [DateTime]::UtcNow.AddSeconds(20)
    do {
        $script:agent.Refresh()
        if ($script:agent.HasExited) { throw 'baseline_agent_exited' }
        try { $baselineReply = Invoke-Control $baselineAgent ([ordered]@{ action = 'status' }); break }
        catch { Start-Sleep -Milliseconds 250 }
    } while ([DateTime]::UtcNow -lt $until)
    if ($null -eq $baselineReply) { throw 'baseline_agent_not_ready' }
    $script:phase = 'baseline_agent_status_validation'
    $script:baselineStatus = Check-OfflineStatus $baselineReply
    $script:phase = 'baseline_account_inventory_before_add'
    $beforeAccountAdd = Get-AccountSnapshot $baselineAgent
    $script:phase = 'baseline_synthetic_account_add'
    $accountAdd = Invoke-Control -AgentPath $baselineAgent -Request ([ordered]@{ action = 'account_add'; label = 'Synthetic Acceptance' })
    if ($accountAdd.ok -ne $true -or [string]::IsNullOrWhiteSpace([string]$accountAdd.data.id)) { throw 'synthetic_account_add_failed' }
    $addedProfileId = [string]$accountAdd.data.id
    $script:phase = 'baseline_account_inventory_after_add'
    $afterAccountAdd = Get-AccountSnapshot $baselineAgent
    if ($afterAccountAdd.count -ne ($beforeAccountAdd.count + 1) -or $addedProfileId -cnotin $afterAccountAdd.ids) { throw 'synthetic_account_add_not_persisted' }
    $script:baselineProfileMetadata = [ordered]@{ count = $afterAccountAdd.count; profileIdsAndSelectionSha256 = $afterAccountAdd.fingerprint; noConnectedProfiles = $afterAccountAdd.noConnectedProfiles; noMountedProfiles = $afterAccountAdd.noMountedProfiles }
    Add-Event 'synthetic_broker_profile_created' 'passed' @{ profileCount = $script:baselineProfileMetadata.count; profileIdsAndSelectionSha256 = $script:baselineProfileMetadata.profileIdsAndSelectionSha256; noConnectedProfiles = $true; noMountedProfiles = $true }
    $script:phase = 'busy_installer_invocation'
    $busy = Run-Process -Path $script:final.installerPath -Arguments @('/S', "/D=$script:installRoot") -TimeoutMs 180000
    $script:busyInstallExit = $busy.exitCode
    $script:phase = 'busy_agent_process_state'
    $script:agent.Refresh()
    if ($script:busyInstallExit -eq 0 -or $script:agent.HasExited) { throw 'busy_guard_did_not_fail_closed' }
    $script:phase = 'busy_payload_retention'
    $afterBusy = Check-InstalledFiles $script:baseline
    $script:phase = 'busy_synthetic_data_retention'
    $busyData = Check-DataRetention
    $script:phase = 'busy_registry_check'
    $script:registration.baseline = Check-InstallRegistration $script:baseline.version
    $script:phase = 'busy_agent_postattempt_status'
    $script:baselineStatus = Check-OfflineStatus (Invoke-Control $baselineAgent ([ordered]@{ action = 'status' }))
    $script:phase = 'busy_guard_receipt'
    Add-Event 'busy_guard' 'passed' @{ installerExitCode = $script:busyInstallExit; baselineFilesUnchanged = ($afterBusy.Count -eq $script:baselineFiles.Count); syntheticDataUnchanged = $true; dpapiDecryptSucceeded = $busyData.dpapiCurrentUserDecryptSucceeded; registeredAppCount = $script:registration.baseline.entries; agentStillRunning = $true; connected = $script:baselineStatus.connected; mounted = $script:baselineStatus.mounted }

    $script:phase = 'baseline_agent_shutdown'
    $script:baselineAgentExit = Stop-Agent
    if ($script:baselineAgentExit -ne 0) { throw 'baseline_agent_shutdown_failed' }
    Add-Event 'baseline_agent_shutdown' 'passed' @{ exitCode = $script:baselineAgentExit }

    $script:phase = 'final_in_place_upgrade'
    $upgrade = Run-Process -Path $script:final.installerPath -Arguments @('/S', "/D=$script:installRoot") -TimeoutMs 180000
    $script:finalInstallExit = $upgrade.exitCode
    if ($script:finalInstallExit -ne 0) { throw 'final_installer_failed' }
    $script:finalFiles = Check-InstalledFiles $script:final
    $script:registration.final = Check-InstallRegistration $script:final.version
    $script:shortcutCounts.final = Check-StartMenuShortcut
    $script:retained = Check-DataRetention
    Add-Event 'final_in_place_upgrade' 'passed' @{ exitCode = $script:finalInstallExit; installedPayloadCount = $script:finalFiles.Count; uninstallEntryCount = $script:registration.final.entries; startMenuShortcuts = $script:shortcutCounts.final; dpapiDecryptSucceeded = $true; settingsRetained = $true; syntheticDocumentRetained = $true }

    $finalAgent = Join-Path $script:installRoot 'raiun-agent.exe'
    $script:phase = 'final_agent_process_start'
    Start-Agent $finalAgent
    Add-Event 'final_agent_process_start' 'passed'
    $script:phase = 'final_agent_status_request'
    $until = [DateTime]::UtcNow.AddSeconds(20)
    $script:agent.Refresh()
    $finalReply = $null
    do {
        if ($script:agent.HasExited) { throw 'final_agent_exited' }
        try { $reply = Invoke-Control $finalAgent ([ordered]@{ action = 'status' }) }
        catch { Start-Sleep -Milliseconds 250; continue }
        # The beta answers status while its protected profile checks are in progress.
        # Only this exact interim reply can wait within the existing readiness window.
        if ($isBetaUpgrade -and $reply.ok -is [bool] -and -not $reply.ok -and
            $reply.error -is [string] -and $reply.error -ceq 'The account broker is initializing') {
            $script:initializingReplies++
            if ($script:initializingReplies -eq 1) { Add-Event 'final_broker_initializing' 'waiting' }
            Start-Sleep -Milliseconds 250
            continue
        }
        $finalReply = $reply
        break
    } while ([DateTime]::UtcNow -lt $until)
    if ($null -eq $finalReply) { throw 'final_agent_not_ready' }
    $script:phase = 'final_agent_status_validation'
    $script:finalStatus = Check-OfflineStatus $finalReply -RequireFolderSettings $true
    $script:phase = 'final_broker_profile_retention'
    $finalProfileSnapshot = Get-AccountSnapshot $finalAgent
    if ($finalProfileSnapshot.count -ne $script:baselineProfileMetadata.count -or
        $finalProfileSnapshot.fingerprint -cne $script:baselineProfileMetadata.profileIdsAndSelectionSha256) { throw 'synthetic_account_metadata_not_retained' }
    $script:finalProfileMetadata = [ordered]@{ count = $finalProfileSnapshot.count; profileIdsAndSelectionSha256 = $finalProfileSnapshot.fingerprint; noConnectedProfiles = $finalProfileSnapshot.noConnectedProfiles; noMountedProfiles = $finalProfileSnapshot.noMountedProfiles }
    Add-Event 'synthetic_broker_profile_retained' 'passed' @{ profileCount = $script:finalProfileMetadata.count; profileIdsAndSelectionSha256 = $script:finalProfileMetadata.profileIdsAndSelectionSha256; noConnectedProfiles = $true; noMountedProfiles = $true }
    $script:phase = 'final_pair_update_validation'
    $invalid = Invoke-Control $finalAgent ([ordered]@{ action = 'pair_update'; id = 'acceptance-incomplete-pair' })
    if ($invalid.ok -ne $false -or [string]$invalid.error -cne 'Invalid folder request') { throw 'incomplete_pair_update_validation_not_rejected' }
    $script:invalidPairRejected = $true
    $script:phase = 'final_postvalidation_status'
    $afterInvalid = Check-OfflineStatus (Invoke-Control $finalAgent ([ordered]@{ action = 'status' }))
    if ($afterInvalid.authGeneration -ne $script:finalStatus.authGeneration -or $afterInvalid.folderSettingsSupported -ne $true) { throw 'invalid_pair_update_changed_agent_state' }
    Add-Event 'final_agent_capability' 'passed' @{ folderSettingsSupported = $script:finalStatus.folderSettingsSupported; incompletePairUpdateRejected = $true; connected = $script:finalStatus.connected; mounted = $script:finalStatus.mounted }

    $script:phase = 'final_agent_shutdown'
    $script:finalAgentExit = Stop-Agent
    if ($script:finalAgentExit -ne 0) { throw 'final_agent_shutdown_failed' }
    Add-Event 'final_agent_shutdown' 'passed' @{ exitCode = $script:finalAgentExit }
    $script:result = 'passed'
    $transition = if ($script:baseline.version -eq $script:final.version) { 'same-version candidate-to-final' } else { "$($script:baseline.version)-to-$($script:final.version) in-place upgrade" }
    Add-Event 'acceptance' 'passed' @{ transition = $transition; version = $script:final.version }
} catch {
    $script:controlFailureBeforeCleanup = $script:lastControlFailure
    $script:failure = $script:phase + ':' + $_.Exception.GetType().Name
    Add-Event $script:phase 'failed' @{ exceptionType = $_.Exception.GetType().Name }
} finally {
    $childrenStopped = ($null -eq $script:agent)
    if ($null -ne $script:agent) {
        try {
            $cleanupExit = Stop-Agent
            $childrenStopped = ($null -eq $script:agent)
            Add-Event 'agent_cleanup' 'passed' @{ exitCode = $cleanupExit }
        } catch {
            Add-Event 'agent_cleanup' 'failed' @{ exceptionType = $_.Exception.GetType().Name }
            $script:result = 'failed'
            if ($null -eq $script:failure) { $script:failure = 'agent_cleanup:' + $_.Exception.GetType().Name }
            try {
                $script:agent.Refresh()
                if ($script:agent.HasExited) {
                    $script:agent.Dispose()
                    $script:agent = $null
                    $script:agentPath = $null
                }
            } catch { }
            $childrenStopped = ($null -eq $script:agent)
        }
    }
    if ($null -ne $script:tokenOwnerScope) {
        if ($childrenStopped) {
            try {
                $script:tokenOwnerScope.Dispose()
                $script:tokenOwnerFacts.restoredToOriginalOwner = $script:tokenOwnerScope.RestoredToOriginalOwner
                Add-Event 'runner_default_owner_restore' 'passed' @{ restoredToOriginalOwner = $script:tokenOwnerFacts.restoredToOriginalOwner }
            } catch {
                $script:tokenOwnerFacts.restoredToOriginalOwner = $false
                $script:result = 'failed'
                if ($null -eq $script:failure) { $script:failure = 'runner_default_owner_restore:' + $_.Exception.GetType().Name }
                Add-Event 'runner_default_owner_restore' 'failed' @{ exceptionType = $_.Exception.GetType().Name }
            }
        } else {
            $script:tokenOwnerFacts.restoredToOriginalOwner = $false
            $script:tokenOwnerFacts.restoreSkipped = 'owned_agent_still_running'
            $script:result = 'failed'
            if ($null -eq $script:failure) { $script:failure = 'runner_default_owner_restore:owned_agent_still_running' }
            Add-Event 'runner_default_owner_restore' 'skipped' @{ reason = 'owned_agent_still_running' }
        }
    }
    if ($null -ne $script:startupAppData) { $env:APPDATA = $script:startupAppData }
    if ($null -ne $script:startupLocalAppData) { $env:LOCALAPPDATA = $script:startupLocalAppData }
    $receipt = [ordered]@{
        schema = 'raiun-windows-installed-package-acceptance-v1'
        acceptanceMode = $AcceptanceMode
        result = $script:result
        failure = $script:failure
        platform = 'windows-2022-github-hosted'
        baselineSourceCommit = if ($script:baseline) { $script:baseline.sourceCommit } elseif ($isUpgrade) { '26ccf130b3274d1f3ae9661b62bc19cb7cfd33b4' } else { '1c60b4e6d7084ff5c3ba3f96b547d028e4c171cc' }
        finalSourceCommit = if ($script:final) { $script:final.sourceCommit } elseif ($isUpgrade) { $ExpectedFinalSourceCommit } else { '26ccf130b3274d1f3ae9661b62bc19cb7cfd33b4' }
        expectedFinalSourceCommit = if ($isUpgrade) { $ExpectedFinalSourceCommit } else { $null }
        expectedFinalInstallerSha256 = if ($isUpgrade) { $ExpectedFinalInstallerSha256.ToLowerInvariant() } else { $null }
        expectedFinalManifestSha256 = if ($isUpgrade) { $ExpectedFinalManifestSha256.ToLowerInvariant() } else { $null }
        baselineInstallerSha256 = if ($script:baseline) { $script:baseline.installerSha256 } else { $null }
        finalInstallerSha256 = if ($script:final) { $script:final.installerSha256 } else { $null }
        baselineInstallerExitCode = $script:baselineInstallExit
        busyAttemptExitCode = $script:busyInstallExit
        finalInstallerExitCode = $script:finalInstallExit
        sameUserSidSha256 = $script:sidHash
        runnerTokenContext = $script:tokenFacts
        tokenOwnerScope = $script:tokenOwnerFacts
        baselineFiles = $script:baselineFiles
        finalFiles = $script:finalFiles
        busyGuard = ($null -ne $script:busyInstallExit -and $script:busyInstallExit -ne 0)
        registeredApp = $script:registration
        startMenuShortcuts = $script:shortcutCounts
        retainedData = $script:retained
        baselineProfileMetadata = $script:baselineProfileMetadata
        finalProfileMetadata = $script:finalProfileMetadata
        baselineAgentStatus = $script:baselineStatus
        finalAgentStatus = $script:finalStatus
        incompletePairUpdateRejected = $script:invalidPairRejected
        initializingReplies = $script:initializingReplies
        controlFailureBeforeCleanup = $script:controlFailureBeforeCleanup
        lastControlFailure = $script:lastControlFailure
        baselineAgentExitCode = $script:baselineAgentExit
        finalAgentExitCode = $script:finalAgentExit
        artifacts = [ordered]@{
            baseline = if ($isUpgrade) { [ordered]@{ runId = 40504819643; artifactId = 12736215723; digest = 'sha256:25be0807fbdecfb12afa6eb8462873dae2460fd8aaa1d89362da31190d12e063' } } else { [ordered]@{ runId = 40463700987; artifactId = 12716153861; digest = 'sha256:dbe40aaad17370605aea25409e2a93ca30f879901502d21a7b458f7a30d962c5' } }
            final = if ($isUpgrade) { [ordered]@{ sourceCommit = $ExpectedFinalSourceCommit; manifestSha256 = $ExpectedFinalManifestSha256.ToLowerInvariant(); installerSha256 = $ExpectedFinalInstallerSha256.ToLowerInvariant() } } else { [ordered]@{ runId = 40504819643; artifactId = 12736215723; digest = 'sha256:25be0807fbdecfb12afa6eb8462873dae2460fd8aaa1d89362da31190d12e063' } }
        }
        events = @($script:events.ToArray())
    }
    $json = ConvertTo-Json -InputObject $receipt -Depth 10
    [IO.File]::WriteAllText((Join-Path $OutputDirectory 'acceptance-receipt.json'), $json + "`n", [Text.UTF8Encoding]::new($false))
    if ((Get-Item -LiteralPath (Join-Path $OutputDirectory 'acceptance.log')).Length -gt 32768) { throw 'acceptance_log_exceeded_bound' }
}

if ($script:result -cne 'passed') { throw "Windows installed-package acceptance failed ($($script:failure))." }
