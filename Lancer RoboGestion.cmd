@echo off
rem Lance RoboGestion (aucun droit administrateur requis)
start "" powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File "%~dp0RoboGestion.ps1"
