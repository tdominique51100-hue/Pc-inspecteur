@echo off
rem Lance PC Inspecteur (demande les droits administrateur)
cd /d "%~dp0"
start "" powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File "%~dp0PCInspecteur.ps1"
