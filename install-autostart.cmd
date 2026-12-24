@echo off
setlocal
powershell -NoProfile -Command "$dir='%~dp0'; $startup=[Environment]::GetFolderPath('Startup'); $s=(New-Object -ComObject WScript.Shell).CreateShortcut((Join-Path $startup 'VM Agent.lnk')); $s.TargetPath=(Join-Path $dir 'start-vm-agent.cmd'); $s.WorkingDirectory=$dir; $s.WindowStyle=7; $s.Description='VM Agent for VM Remote app'; $s.Save(); Write-Output ('Autostart shortcut created: ' + $s.FullName)"
