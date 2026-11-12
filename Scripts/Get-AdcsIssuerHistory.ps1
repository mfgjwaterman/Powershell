#requires -Version 5.1
<#
.SYNOPSIS
    Inventories AD CS issuer generations and certificates issued by each CA generation.
.DESCRIPTION
    Read-only analysis of the AD CS CA database using certutil -view CSV. Supports
    issuer-generation inventory, a summary, valid certificates for one generation,
    and valid certificates from earlier generations. Optional CSV export, expired
    certificate inclusion, and revoked certificate exclusion are supported.

    IssuerNameID is decoded as CA Version (high 16 bits = key index,
    low 16 bits = certificate index). It identifies the issuer generation in
    the CA database; it does not prove cryptographic AKI/SKI correspondence.

    Missing dates (including certutil EMPTY) are represented as null. Such
    records are counted in Summary.UnknownDates and excluded from date-valid results.

    For local CA queries, the newest registered CA certificate is identified
    through CACertHash and LocalMachine\My. Its Microsoft CA Version extension
    (OID 1.3.6.1.4.1.311.21.1) provides the generation ID. This is a
    documented inference, not proof of the CA service's active signing key.
    If the registry order and certificate dates disagree, the script fails
    closed and requires -CurrentIssuerNameID. No database-max fallback is used.

    'Valid' here means within the certificate validity period. Revocation is
    not evaluated unless -ExcludeRevoked is specified; that filter relies on
    the CA database's revocation fields and is not an online revocation check.
.PARAMETER ListIssuers
    List unique issuer generations found among issued certificates.
.PARAMETER ShowValidPrevious
    Show certificates issued by generations other than the current CA generation.
.PARAMETER ShowValid
    Show certificates for one specified IssuerNameID.
.PARAMETER Summary
    Show counts per issuer generation, including expired, not-yet-valid, unknown-date and
    database-revoked counts.
.PARAMETER IssuerNameID
    Issuer generation ID for -ShowValid. 0, 65537 and 131074 represent
    CA Version 0.0, 1.1 and 2.2 respectively.
.PARAMETER CurrentIssuerNameID
    Explicit current issuer generation ID for -ShowValidPrevious. Overrides
    automatic detection. Useful when querying a remote CA.
.PARAMETER IncludeExpired
    With -ShowValid or -ShowValidPrevious, include expired and not-yet-valid
    certificates (all issuance dates).
.PARAMETER ExcludeRevoked
    With certificate-detail modes, exclude records with a revocation date.
.PARAMETER CAConfig
    CA configuration in Server\CAName format. When omitted, uses the active
    CA on the local computer. Current-generation auto-detection is local only and warns about its inference.
.PARAMETER ExportCsv
    Full CSV output path. Parent directories are created if necessary.
    When there are zero matching records, a header-only CSV is written.
.EXAMPLE
    .\Get-AdcsIssuerHistory.ps1 -ListIssuers
    Lists issuer generations and the number of issued certificates.
.EXAMPLE
    .\Get-AdcsIssuerHistory.ps1 -ShowValid -IssuerNameID 65537
    Shows currently date-valid certificates issued by CA Version 1.1.
.EXAMPLE
    .\Get-AdcsIssuerHistory.ps1 -ShowValidPrevious
    Detects the newest locally registered CA generation and lists earlier valid certificates.
.EXAMPLE
    .\Get-AdcsIssuerHistory.ps1 -ShowValidPrevious -CurrentIssuerNameID 131074
    Shows date-valid certificates from earlier generations, excluding 2.2.
.EXAMPLE
    .\Get-AdcsIssuerHistory.ps1 -ShowValid -IssuerNameID 0 -ExcludeRevoked -ExportCsv C:\Temp\CA-0.csv
    Exports unexpired, effective and not database-revoked certificates.
.EXAMPLE
    .\Get-AdcsIssuerHistory.ps1 -Summary -ExportCsv C:\Temp\CA-Summary.csv
    Exports a per-generation inventory including expiration/revocation counts.
.EXAMPLE
    .\Get-AdcsIssuerHistory.ps1 -ShowValid -IssuerNameID 0 -IncludeExpired
    Shows all issued records for generation 0.0, including expired records.
.NOTES
    Version: 1.0.3
    Windows PowerShell 5.1; run with rights to query the CA database.
    certutil output column names are expected in English, as observed in the
    tested lab. The script validates these names and fails with a clear error
    when the installed OS language produces different CSV headers.
    Certificate history can be incomplete if the CA database was replaced.
    Read-only: no CA configuration or certificate records are modified.
#>
[CmdletBinding(DefaultParameterSetName='List')]
param(
    [Parameter(Mandatory=$true,ParameterSetName='List')][switch]$ListIssuers,
    [Parameter(Mandatory=$true,ParameterSetName='Previous')][switch]$ShowValidPrevious,
    [Parameter(Mandatory=$true,ParameterSetName='Specific')][switch]$ShowValid,
    [Parameter(Mandatory=$true,ParameterSetName='Summary')][switch]$Summary,
    [Parameter(Mandatory=$true,ParameterSetName='Specific')][ValidateRange(0,4294967295)][long]$IssuerNameID,
    [Parameter(ParameterSetName='Previous')][ValidateRange(0,4294967295)][long]$CurrentIssuerNameID = -1,
    [Parameter(ParameterSetName='Specific')][Parameter(ParameterSetName='Previous')][switch]$IncludeExpired,
    [Parameter(ParameterSetName='Specific')][Parameter(ParameterSetName='Previous')][switch]$ExcludeRevoked,
    [string]$CAConfig,
    [string]$ExportCsv
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Invoke-CertutilCsv {
    param([string[]]$Arguments)
    $lines = @(& certutil.exe @Arguments 2>&1)
    if ($LASTEXITCODE -ne 0) { throw "certutil failed (exit $LASTEXITCODE): $($lines -join [Environment]::NewLine)" }
    $csvLines = @($lines | Where-Object { $_ -is [string] -and $_.TrimStart().StartsWith('"') })
    if ($csvLines.Count -eq 0) { throw 'certutil returned no CSV header. Check database access and certutil output.' }
    return @($csvLines | ConvertFrom-Csv)
}
function Get-CAName {
    param([string]$Config)
    if ($Config) {
        if ($Config -notmatch '^[^\\]+\\([^\\]+)$') { throw 'CAConfig must have the form Server\CAName.' }
        return $Matches[1]
    }
    try { $name = [string](Get-ItemPropertyValue -Path 'HKLM:\SYSTEM\CurrentControlSet\Services\CertSvc\Configuration' -Name Active) }
    catch { throw 'Cannot find the local active CA. Run on a CA or provide -CAConfig Server\CAName.' }
    if ([string]::IsNullOrWhiteSpace($name)) { throw 'Active CA name is empty.' }
    return $name.Trim()
}
function Convert-IssuerNameId {
    param([string]$Value)
    $s = $Value.Trim()
    if ($s -match '^0[xX]([0-9a-fA-F]+)(?:\s|$)') { return [long][Convert]::ToInt64($Matches[1],16) }
    if ($s -match '^([0-9]+)(?:\s|$)') { return [long]::Parse($Matches[1],[Globalization.CultureInfo]::InvariantCulture) }
    throw "Unrecognized Issuer Name ID '$Value'."
}
function Get-Version {
    param([long]$Id)
    return ('{0}.{1}' -f (($Id -shr 16) -band 65535),($Id -band 65535))
}
function Convert-CertDate {
    param([AllowNull()][string]$Value)
    $s = ([string]$Value).Trim().Trim('"')
    if ([string]::IsNullOrWhiteSpace($s) -or $s -match '^(?i:EMPTY|NULL|N/A|<EMPTY>|<NULL>)$') { return $null }
    # certutil emits localized dates and may omit leading zeroes on either day or month.
    # TryParseExact is deliberately called with ONE format at a time to avoid
    # PowerShell 5.1 overload/array-binding differences.
    $formats = @(
        'd-M-yyyy H:mm', 'd-M-yyyy H:mm:ss', 'dd-MM-yyyy HH:mm', 'dd-MM-yyyy HH:mm:ss',
        'd/M/yyyy H:mm', 'd/M/yyyy H:mm:ss', 'dd/MM/yyyy HH:mm', 'dd/MM/yyyy HH:mm:ss',
        'yyyy-MM-dd HH:mm:ss', 'yyyy-MM-dd HH:mm', 'yyyy-MM-ddTHH:mm:ss',
        'M/d/yyyy h:mm tt', 'M/d/yyyy h:mm:ss tt', 'M/d/yyyy H:mm', 'M/d/yyyy H:mm:ss',
        'M/d/yyyy h:mmtt'
    )
    $cultures = @(
        [Globalization.CultureInfo]::GetCultureInfo('nl-NL'),
        [Globalization.CultureInfo]::GetCultureInfo('en-GB'),
        [Globalization.CultureInfo]::GetCultureInfo('en-US'),
        [Globalization.CultureInfo]::InvariantCulture
    )
    foreach ($culture in $cultures) {
        foreach ($format in $formats) {
            $parsed = [datetime]::MinValue
            if ([datetime]::TryParseExact($s, [string]$format, $culture,
                [Globalization.DateTimeStyles]::AllowWhiteSpaces, [ref]$parsed)) {
                return $parsed
            }
        }
    }
    # Last resort: localized parsing, with NL first so 7-11 means 7 November.
    foreach ($culture in $cultures) {
        $parsed = [datetime]::MinValue
        if ([datetime]::TryParse($s, $culture,
            [Globalization.DateTimeStyles]::AllowWhiteSpaces, [ref]$parsed)) {
            return $parsed
        }
    }
    throw "Cannot parse certificate date '$Value'."
}
function Get-RegisteredCAThumbprints {
    param([string]$CAName)
    $keyPath = "SYSTEM\CurrentControlSet\Services\CertSvc\Configuration\$CAName"
    $key = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($keyPath)
    if ($null -eq $key) { throw "CA registry key not found: HKLM:\$keyPath" }
    try { $values = @($key.GetValue('CACertHash')) }
    finally { $key.Close() }
    if ($values.Count -eq 0) { throw 'CACertHash is empty or missing.' }
    $result = @(
        foreach ($value in $values) {
            $hash = ([string]$value -replace '[^0-9a-fA-F]', '').ToUpperInvariant()
            if ($hash -notmatch '^[0-9A-F]{40}$') { throw "Unexpected CACertHash entry: '$value'" }
            $hash
        }
    )
    return $result
}
function Get-CAVersionFromCertificate {
    param([System.Security.Cryptography.X509Certificates.X509Certificate2]$Certificate)
    $extension = @($Certificate.Extensions | Where-Object { $_.Oid.Value -eq '1.3.6.1.4.1.311.21.1' })
    if ($extension.Count -ne 1) { throw "Expected one CA Version extension for $($Certificate.Thumbprint); found $($extension.Count)." }
    $raw = [byte[]]$extension[0].RawData
    if ($raw.Length -lt 3 -or $raw[0] -ne 2) { throw 'CA Version extension is not a DER INTEGER.' }
    $length = [int]$raw[1]
    if ($length -lt 1 -or $length -gt 5 -or $raw.Length -ne ($length + 2)) { throw 'Invalid CA Version INTEGER length.' }
    if ($length -eq 5 -and $raw[2] -ne 0) { throw 'CA Version INTEGER exceeds 32-bit range.' }
    $number = [long]0
    for ($i = 2; $i -lt $raw.Length; $i++) { $number = ($number -shl 8) -bor [long]$raw[$i] }
    if ($number -gt 4294967295) { throw 'CA Version exceeds 32-bit range.' }
    return $number
}
function Get-CurrentIssuerId {
    param([string]$Config,[string]$CAName)
    if ($Config) { throw 'Automatic generation detection is local only; supply -CurrentIssuerNameID for -CAConfig.' }
    $thumbprints = @(Get-RegisteredCAThumbprints -CAName $CAName)
    $store = New-Object System.Security.Cryptography.X509Certificates.X509Store('My','LocalMachine')
    try {
        $store.Open([System.Security.Cryptography.X509Certificates.OpenFlags]::ReadOnly)
        $certs = @($store.Certificates)
        $matches = @(
            foreach ($hash in $thumbprints) {
                $found = @($certs | Where-Object { $_.Thumbprint -eq $hash })
                if ($found.Count -ne 1) { throw "Registered CA certificate $hash not uniquely found in LocalMachine\My." }
                $cert = $found[0]
                $id = Get-CAVersionFromCertificate -Certificate $cert
                [pscustomobject]@{ Thumbprint=$hash; IssuerNameID=[long]$id; NotBefore=$cert.NotBefore; Subject=$cert.Subject }
            }
        )
    } finally { $store.Close() }
    $distinct = @($matches | Select-Object -ExpandProperty IssuerNameID -Unique)
    if ($distinct.Count -ne $matches.Count) {
        throw 'Multiple registered CA certificates share the same CA Version; cannot select an unambiguous generation.'
    }
    # CACertHash is normally stored in renewal order, but does not independently
    # prove the CA service is currently signing with the last certificate.
    # Require that the last entry also has the latest NotBefore date.
    $candidate = $matches[-1]
    $latest = @($matches | Sort-Object NotBefore -Descending)[0]
    if ($candidate.Thumbprint -ne $latest.Thumbprint) {
        throw 'CACertHash order and CA certificate NotBefore order disagree; specify -CurrentIssuerNameID.'
    }
    Write-Warning "Using latest registered CA certificate $($candidate.Thumbprint) (CA Version $(Get-Version $candidate.IssuerNameID)) as current generation. This does not independently prove the active signing key; override with -CurrentIssuerNameID if needed."
    return [long]$candidate.IssuerNameID
}
function Write-CsvResult {
    param([object[]]$Items,[string]$Destination,[string[]]$Headers)
    $path = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Destination)
    $dir = Split-Path -Path $path -Parent
    if (-not (Test-Path -LiteralPath $dir -PathType Container)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    if ($Items.Count -gt 0) { $Items | Export-Csv -LiteralPath $path -NoTypeInformation -Encoding UTF8 }
    else {
        # Valid header-only CSV, including when there are no matching records.
        ('"' + ($Headers -join '","') + '"') | Set-Content -LiteralPath $path -Encoding UTF8
    }
    Write-Verbose "Exported $($Items.Count) record(s) to $path"
}

$caName = Get-CAName -Config $CAConfig
$columns = 'RequestID,SerialNumber,IssuerNameID,CommonName,NotBefore,NotAfter,RevokedWhen'
$argsCsv = @('-view','-restrict','Disposition=20','-out',$columns,'csv')
if ($CAConfig) { $argsCsv = @('-config',$CAConfig) + $argsCsv }
$rows = @(Invoke-CertutilCsv -Arguments $argsCsv)
$required = @('Issued Request ID','Serial Number','Issuer Name ID','Issued Common Name','Certificate Effective Date','Certificate Expiration Date','Revocation Date')
if ($rows.Count -gt 0) {
    $available = @($rows[0].PSObject.Properties.Name)
    foreach ($header in $required) {
        if ($available -notcontains $header) { throw "Missing CSV column '$header'. Actual columns: $($available -join ', ')" }
    }
}
$records = @(
    foreach ($r in $rows) {
        $id = Convert-IssuerNameId ([string]$r.'Issuer Name ID')
        [pscustomobject]@{
            RequestID = [long]$r.'Issued Request ID'
            CommonName = [string]$r.'Issued Common Name'
            SerialNumber = [string]$r.'Serial Number'
            IssuerNameID = $id
            CAVersion = Get-Version $id
            NotBeforeText = [string]$r.'Certificate Effective Date'
            NotAfterText = [string]$r.'Certificate Expiration Date'
            RevokedWhenText = [string]$r.'Revocation Date'
        }
    }
)
$now = Get-Date
if ($ListIssuers) {
    $result = @($records | Group-Object IssuerNameID | ForEach-Object {
        $first = $_.Group[0]
        [pscustomobject]@{ IssuerNameID=$first.IssuerNameID; CAName=$caName; CAVersion=$first.CAVersion;
            IssuedCertificates=$_.Count; Description="$caName (CA Version $($first.CAVersion))" }
    } | Sort-Object IssuerNameID)
    $headers = @('IssuerNameID','CAName','CAVersion','IssuedCertificates','Description')
} else {
    $dated = @(
        foreach ($r in $records) {
            $from = Convert-CertDate $r.NotBeforeText
            $until = Convert-CertDate $r.NotAfterText
            $revoked = $null
            $revoked = Convert-CertDate $r.RevokedWhenText
            [pscustomobject]@{
                RequestID=$r.RequestID; CommonName=$r.CommonName; SerialNumber=$r.SerialNumber
                IssuerNameID=$r.IssuerNameID; CAVersion=$r.CAVersion
                Issuer="$caName (CA Version $($r.CAVersion))"
                NotBefore=$from; NotAfter=$until; RevokedWhen=$revoked
                IsDateValid=($null -ne $from -and $null -ne $until -and $from -le $now -and $until -gt $now)
                IsExpired=($null -ne $until -and $until -le $now); IsNotYetValid=($null -ne $from -and $from -gt $now)
                IsRevoked=($null -ne $revoked)
            }
        }
    )
    if ($Summary) {
        $result = @($dated | Group-Object IssuerNameID | ForEach-Object {
            $group = @($_.Group); $first = $group[0]
            [pscustomobject]@{
                IssuerNameID=$first.IssuerNameID; CAName=$caName; CAVersion=$first.CAVersion
                IssuedCertificates=$group.Count
                DateValid=@($group | Where-Object { $_.IsDateValid }).Count
                Expired=@($group | Where-Object { $_.IsExpired }).Count
                NotYetValid=@($group | Where-Object { $_.IsNotYetValid }).Count
                Revoked=@($group | Where-Object { $_.IsRevoked }).Count
                UnknownDates=@($group | Where-Object { $null -eq $_.NotBefore -or $null -eq $_.NotAfter }).Count
                DateValidNotRevoked=@($group | Where-Object { $_.IsDateValid -and -not $_.IsRevoked }).Count
            }
        } | Sort-Object IssuerNameID)
        $headers = @('IssuerNameID','CAName','CAVersion','IssuedCertificates','DateValid','Expired','NotYetValid','Revoked','UnknownDates','DateValidNotRevoked')
    } else {
        if ($ShowValidPrevious) {
            if ($CurrentIssuerNameID -ge 0) { $currentId = $CurrentIssuerNameID }
            else {
                try { $currentId = Get-CurrentIssuerId -Config $CAConfig -CAName $caName }
                catch { throw "Cannot determine active CA generation: $($_.Exception.Message) Supply -CurrentIssuerNameID explicitly." }
            }
            Write-Verbose "Current issuer generation: $currentId ($(Get-Version $currentId))"
            $selected = @($dated | Where-Object { $_.IssuerNameID -ne $currentId })
        } else { $selected = @($dated | Where-Object { $_.IssuerNameID -eq $IssuerNameID }) }
        if (-not $IncludeExpired) { $selected = @($selected | Where-Object { $_.IsDateValid }) }
        if ($ExcludeRevoked) { $selected = @($selected | Where-Object { -not $_.IsRevoked }) }
        $result = @($selected | Sort-Object IssuerNameID,NotAfter | Select-Object RequestID,CommonName,SerialNumber,IssuerNameID,Issuer,NotBefore,NotAfter,RevokedWhen,IsRevoked)
        $headers = @('RequestID','CommonName','SerialNumber','IssuerNameID','Issuer','NotBefore','NotAfter','RevokedWhen','IsRevoked')
    }
}
if ($ExportCsv) { Write-CsvResult -Items $result -Destination $ExportCsv -Headers $headers }
$result
