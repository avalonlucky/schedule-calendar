@echo off
setlocal
set "BASE_DIR=%~dp0"
if "%BASE_DIR:~-1%"=="\" set "BASE_DIR=%BASE_DIR:~0,-1%"
set "OPEN_FILE=%~1"
powershell -NoProfile -ExecutionPolicy Bypass -Command "$b=$env:BASE_DIR; $f=$env:OPEN_FILE; $s=Get-ChildItem -LiteralPath $b -Filter 'win-server.ps1' -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1; if(-not $s){ Add-Type -AssemblyName System.Windows.Forms; [void][System.Windows.Forms.MessageBox]::Show('Cannot find win-server.ps1. Please keep the full folder together.','Schedule Manager'); exit 1 }; $q=[char]34; $argsList=@('-NoProfile','-ExecutionPolicy','Bypass','-STA','-File',($q+$s.FullName+$q),'-BaseDir',($q+$b+$q)); if($f){ $argsList += @('-OpenFile',($q+$f+$q)) }; Start-Process powershell.exe -WindowStyle Hidden -ArgumentList $argsList"
