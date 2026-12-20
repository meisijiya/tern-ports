# Verifies the UAC cancel-vs-launch-failure exit code mapping in scripts/ports-elevated.ps1.
# Requires Windows PowerShell 5+.
$ErrorActionPreference = 'Stop'
$scriptPath = (Resolve-Path (Join-Path $PSScriptRoot '..\scripts\ports-elevated.ps1')).Path.Replace("'", "''")

function Invoke-Case([int]$native, [int]$expected) {
	$id = [guid]::NewGuid().ToString('N')
	$child = Join-Path $env:TEMP ("tern-elevated-test-$id.ps1")
	$out = Join-Path $env:TEMP ("tern-elevated-test-$id.json")
	$body = @"
function Start-Process {
	param([string]`$FilePath, [string]`$Verb, [string]`$WindowStyle, [switch]`$Wait, [switch]`$PassThru, [string]`$ArgumentList)
	throw (New-Object System.ComponentModel.Win32Exception($native))
}
& '$scriptPath' -Out '$out'
exit `$LASTEXITCODE
"@
	Set-Content -LiteralPath $child -Value $body -Encoding utf8
	try {
		$previous = $ErrorActionPreference
		$ErrorActionPreference = 'Continue'
		& powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $child 2>$null | Out-Null
		$code = $LASTEXITCODE
		$ErrorActionPreference = $previous
	} finally {
		Remove-Item -LiteralPath $child -Force -ErrorAction SilentlyContinue
		Remove-Item -LiteralPath $out -Force -ErrorAction SilentlyContinue
		Remove-Item -LiteralPath "$out.wrapper.ps1" -Force -ErrorAction SilentlyContinue
		Remove-Item -LiteralPath "$out.err" -Force -ErrorAction SilentlyContinue
	}
	if ($code -ne $expected) {
		throw "Win32 error ${native}: expected exit $expected, got $code"
	}
}

Invoke-Case 1223 1223
Invoke-Case 5 1
Write-Output 'ports-elevated exit-code tests passed'
