# No GUI, network or build. Signs a small file with a certificate made for
# this run and checks what dist/windows/verify-signature.ps1 accepts.
$ErrorActionPreference = 'Stop'
$verify = Join-Path $PSScriptRoot '..\..\dist\windows\verify-signature.ps1'

function Assert-Throws([scriptblock]$Script, [string]$Pattern, [string]$Message) {
    $thrown = $null
    try { & $Script | Out-Null } catch { $thrown = "$_" }
    if ($null -eq $thrown -or $thrown -notmatch $Pattern) {
        throw "$Message`: expected an error matching '$Pattern', got '$thrown'"
    }
}

$work = Join-Path ([System.IO.Path]::GetTempPath()) ('ghostwin-signature-test-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $work | Out-Null
$certificate = $null
try {
    # An unsigned program file, without a compiler: a library that
    # PowerShell writes is one. Windows PowerShell goes by the name to
    # choose what it writes, so the library gets its other name afterwards.
    $unsigned = Join-Path $work 'unsigned.exe'
    $library = Join-Path $work 'unsigned.dll'
    Add-Type -TypeDefinition 'public class GhostWinSignatureTest {}' -OutputAssembly $library -OutputType Library
    Move-Item -LiteralPath $library -Destination $unsigned
    foreach ($mode in 'release', 'test') {
        Assert-Throws { & $verify -Path $unsigned -Mode $mode } 'unsigned\.exe is not signed' "an unsigned file, $mode"
    }

    # The private key has to be in a store for Set-AuthenticodeSignature.
    # The certificate is trusted by nothing and is removed below.
    $certificate = New-SelfSignedCertificate -Type CodeSigningCert -Subject 'CN=GhostWin signature test' `
        -CertStoreLocation Cert:\CurrentUser\My -NotAfter (Get-Date).AddDays(1)
    # The console launcher is a program whose name ends in .com.
    foreach ($name in 'signed.exe', 'signed.com') {
        $signed = Join-Path $work $name
        Copy-Item -LiteralPath $unsigned -Destination $signed
        Set-AuthenticodeSignature -LiteralPath $signed -Certificate $certificate -HashAlgorithm SHA256 | Out-Null
        $line = & $verify -Path $signed -Mode test
        if ("$line" -notmatch "^$([regex]::Escape($name)): .*signed by 'GhostWin signature test'.*no timestamp") {
            throw "A test signature on $name was reported as: $line"
        }
        Assert-Throws { & $verify -Path $signed } 'is not valid' "an untrusted signature on $name, release"
    }

    # The release workflow has the launcher signed under a name that ends
    # in .exe and gives it its own name afterwards. The signature covers
    # the content, not the name.
    $renamed = Join-Path $work 'renamed.com'
    Copy-Item -LiteralPath (Join-Path $work 'signed.exe') -Destination $renamed
    $line = & $verify -Path $renamed -Mode test
    if ("$line" -notmatch "^renamed\.com: .*signed by 'GhostWin signature test'") {
        throw "A file renamed after signing was reported as: $line"
    }

    # One file out of several fails the whole call.
    Assert-Throws { & $verify -Path (Join-Path $work 'signed.exe'), $unsigned -Mode test } 'unsigned\.exe is not signed' 'one unsigned file among signed ones'

    # A byte changed after signing. Offset 2 of the DOS header is not
    # read when the file is loaded, but it is part of the signed hash.
    $tampered = Join-Path $work 'tampered.exe'
    $bytes = [System.IO.File]::ReadAllBytes((Join-Path $work 'signed.exe'))
    $bytes[2] = $bytes[2] -bxor 0xff
    [System.IO.File]::WriteAllBytes($tampered, $bytes)
    foreach ($mode in 'release', 'test') {
        Assert-Throws { & $verify -Path $tampered -Mode $mode } 'changed after it was signed' "a changed file, $mode"
    }

    # A valid signature from a real publisher: PowerShell 7, which
    # Microsoft signs in the file itself.
    $pwsh = Get-Command pwsh.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    $real = if ($pwsh) { Get-AuthenticodeSignature -LiteralPath $pwsh.Source } else { $null }
    if ($real -and $real.Status -eq 'Valid' -and "$($real.SignatureType)" -ceq 'Authenticode') {
        $publisher = $real.SignerCertificate.GetNameInfo(
            [System.Security.Cryptography.X509Certificates.X509NameType]::SimpleName, $false)
        $line = & $verify -Path $pwsh.Source -Publisher $publisher
        if ("$line" -notmatch "^pwsh\.exe: Valid, signed by '$([regex]::Escape($publisher))'.*, timestamped$") {
            throw "A valid signature was reported as: $line"
        }
        Assert-Throws { & $verify -Path $pwsh.Source } "not by 'SignPath Foundation'" 'another publisher'
    } else {
        Write-Output 'SKIP=no pwsh.exe with a signature of its own; the release mode success case did not run'
    }

    # A file signed only through a Windows catalog has no signature that
    # travels with it.
    $catalog = Join-Path $env:WINDIR 'System32\whoami.exe'
    $listed = Get-AuthenticodeSignature -LiteralPath $catalog
    if ("$($listed.SignatureType)" -ceq 'Catalog') {
        Assert-Throws { & $verify -Path $catalog -Publisher 'Microsoft Windows' } 'no signature of its own' 'a catalog signature'
    } else {
        Write-Output 'SKIP=whoami.exe is not catalog signed here'
    }

    Write-Output 'PASS=signature verification'
} finally {
    if ($certificate) {
        Remove-Item -LiteralPath "Cert:\CurrentUser\My\$($certificate.Thumbprint)" -DeleteKey -ErrorAction SilentlyContinue
        if (Test-Path -LiteralPath "Cert:\CurrentUser\My\$($certificate.Thumbprint)") {
            Remove-Item -LiteralPath "Cert:\CurrentUser\My\$($certificate.Thumbprint)" -Force
        }
    }
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}
