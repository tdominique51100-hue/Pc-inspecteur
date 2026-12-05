@echo off
rem Recompile "PC Inspecteur.exe" sous Windows avec le compilateur C# integre a .NET Framework 4.
cd /d "%~dp0.."
set CSC=%WINDIR%\Microsoft.NET\Framework64\v4.0.30319\csc.exe
if not exist "%CSC%" set CSC=%WINDIR%\Microsoft.NET\Framework\v4.0.30319\csc.exe
"%CSC%" /nologo /target:winexe /platform:anycpu /optimize /codepage:65001 /win32icon:icone.ico ^
  /resource:PCInspecteur.ps1,PCInspecteur.ps1 /resource:composants.json,composants.json /resource:icone.ico,icone.ico ^
  /out:"PC Inspecteur.exe" exe\Lanceur.cs
if errorlevel 1 (echo Echec de la compilation.) else (echo "PC Inspecteur.exe" genere.)
pause
