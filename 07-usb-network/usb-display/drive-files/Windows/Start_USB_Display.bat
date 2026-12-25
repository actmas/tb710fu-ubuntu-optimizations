@echo off
chcp 65001 >nul
title TB710FU USB-C Portable Display Helper (3.2K 120Hz)
echo ============================================================
echo   TB710FU USB-C Portable Display (5 Gbps Direct + Virtual Screen)
echo   Tablet Fixed IP: 10.42.44.1
echo ============================================================
echo.

set "APOLLO_EXE=C:\Program Files\Apollo\apollo.exe"
set "SUNSHINE_EXE=C:\Program Files\Sunshine\sunshine.exe"
set "INSTALLER=%~dp0Apollo-Setup.exe"

if exist "%APOLLO_EXE%" (
    echo [OK] Apollo is already installed.
    sc start ApolloService >nul 2>&1
    echo Opening Apollo Web UI for pairing / settings...
    start "" "https://localhost:47990"
    goto :done
)

if exist "%SUNSHINE_EXE%" (
    echo [OK] Sunshine is already installed.
    sc start SunshineService >nul 2>&1
    start "" "https://localhost:47990"
    goto :done
)

echo [INFO] Apollo not detected on this PC.
if exist "%INSTALLER%" (
    echo Launching offline installer directly from TB710FU virtual drive...
    echo (Apollo includes built-in Virtual Display: auto-creates 3200x2000@120Hz extended screen!)
    echo.
    start "" "%INSTALLER%"
) else (
    echo [WARN] Offline installer not found in drive. Please open README_Display_Guide.html.
)

:done
echo.
echo Next step on TB710FU tablet:
echo   Open "USB Portable Display" -> Click "Launch Moonlight" -> Connect to this PC!
echo.
pause
