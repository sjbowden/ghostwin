<#
.SYNOPSIS
Fails unless every given file carries an intact Authenticode signature.

.DESCRIPTION
The release workflow runs this on each file that comes back from the signing
service, before the file is packaged or published.

  release  the signature must be valid on this machine, embedded in the
           file, and made by -Publisher
  test     for the signing service's test certificate, which no machine
           trusts: the file must be signed and unchanged since

Prints one line per file.
#>
param(
    [Parameter(Mandatory = $true)][string[]]$Path,
    [ValidateSet('release', 'test')][string]$Mode = 'release',
    # The common name of the certificate that signs releases.
    [string]$Publisher = 'SignPath Foundation'
)

$ErrorActionPreference = 'Stop'

foreach ($item in $Path) {
    $file = Get-Item -LiteralPath $item
    $signature = Get-AuthenticodeSignature -LiteralPath $file.FullName
    $name = $file.Name
    if ($signature.Status -eq 'NotSigned' -or -not $signature.SignerCertificate) {
        throw "$name is not signed."
    }
    if ($signature.Status -eq 'HashMismatch') {
        throw "$name was changed after it was signed."
    }
    # A signature in a Windows catalog does not travel with the file.
    if ("$($signature.SignatureType)" -cne 'Authenticode') {
        throw "$name has no signature of its own ($($signature.SignatureType))."
    }
    $signer = $signature.SignerCertificate.GetNameInfo(
        [System.Security.Cryptography.X509Certificates.X509NameType]::SimpleName, $false)
    if ($Mode -eq 'release') {
        if ($signature.Status -ne 'Valid') {
            throw "The signature of $name is not valid: $($signature.Status). $($signature.StatusMessage)"
        }
        if ($signer -cne $Publisher) {
            throw "$name is signed by '$signer', not by '$Publisher'."
        }
    } elseif ($signature.Status -notin 'Valid', 'UnknownError', 'NotTrusted') {
        # An untrusted root is reported as UnknownError.
        throw "The signature of $name is not usable: $($signature.Status). $($signature.StatusMessage)"
    }
    # Without a timestamp the signature ends with the certificate.
    $stamp = if ($signature.TimeStamperCertificate) { 'timestamped' } else { 'no timestamp' }
    if ($Mode -eq 'release' -and -not $signature.TimeStamperCertificate) {
        throw "The signature of $name has no timestamp."
    }
    Write-Output ("{0}: {1}, signed by '{2}' ({3}), {4}" -f $name, $signature.Status, $signer,
        $signature.SignerCertificate.Thumbprint, $stamp)
}
