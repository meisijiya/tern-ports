<#
.SYNOPSIS
Runs the read-only ports probe elevated and writes its JSON to -Out.

.DESCRIPTION
Re-launches itself through Windows UAC when not already elevated. The plugin
never sees or stores credentials: a standard user enters them in the native
UAC prompt. The elevated child runs scripts/ports.ps1 and creates -Out fresh
(CreateNew) so an existing file is never overwritten.
#>
param([Parameter(Mandatory = $true)][string] $Out)

$ErrorActionPreference = 'Stop'

$ElevationCancelledExit = 1223

$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = New-Object Security.Principal.WindowsPrincipal($identity)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
	$scriptPath = $PSCommandPath
	$errFile = "$Out.err"
	$wrapperFile = "$Out.wrapper.ps1"
	$escapedScript = $scriptPath.Replace("'", "''")
	$escapedOut = $Out.Replace("'", "''")
	$escapedErr = $errFile.Replace("'", "''")
	$wrapper = @"
try { & '$escapedScript' -Out '$escapedOut'; if (`$LASTEXITCODE) { exit `$LASTEXITCODE }; exit 0 }
catch { `$_.Exception.Message | Out-File -LiteralPath '$escapedErr' -Encoding utf8; exit 1 }
"@
	$exitCode = 1
	try {
		Set-Content -LiteralPath $wrapperFile -Value $wrapper -Encoding utf8
		$arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}"' -f $wrapperFile
		$child = $null
		try {
			$child = Start-Process powershell.exe -Verb RunAs -WindowStyle Hidden -Wait -PassThru -ArgumentList $arguments
		}
		catch {
			$native = 0
			$ex = $_.Exception
			while ($ex) {
				if ($ex -is [System.ComponentModel.Win32Exception]) {
					$native = $ex.NativeErrorCode
					break
				}
				$ex = $ex.InnerException
			}
			[Console]::Error.WriteLine($_.Exception.Message)
			if ($native -eq $ElevationCancelledExit) {
				$exitCode = $ElevationCancelledExit
			} else {
				$exitCode = 1
			}
		}
		if ($child) {
			$exitCode = [int]$child.ExitCode
			$errText = ''
			if (Test-Path -LiteralPath $errFile) {
				try { $errText = Get-Content -Raw -LiteralPath $errFile -ErrorAction SilentlyContinue } catch { }
			}
			if ($errText) { [Console]::Error.WriteLine($errText) }
		}
	}
	catch {
		[Console]::Error.WriteLine($_.Exception.Message)
		$exitCode = 1
	}
	finally {
		foreach ($path in @($wrapperFile, $errFile)) {
			try { if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force } } catch { }
		}
	}
	exit $exitCode
}

$output = & "$PSScriptRoot\ports.ps1"
$text = (@($output) -join "`n")
$bytes = [Text.Encoding]::UTF8.GetBytes($text)
$stream = [IO.File]::Open($Out, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::Read)
try {
	$stream.Write($bytes, 0, $bytes.Length)
}
finally {
	$stream.Dispose()
}
