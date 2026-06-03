@echo off
setlocal

set "URL=%~1"
if "%URL%"=="" (
  set /p "URL=Paste product URL: "
)
if "%URL%"=="" (
  echo No URL provided, exit.
  exit /b 1
)

if "%~2"=="" (
  if defined SHOPIFY_STORE_PASSWORD (
    set "PASSWORD=%SHOPIFY_STORE_PASSWORD%"
    powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0Download-ShopifyProduct.ps1" -ProductUrl "%URL%" -Password "%PASSWORD%"
  ) else (
    powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0Download-ShopifyProduct.ps1" -ProductUrl "%URL%"
  )
) else (
  powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0Download-ShopifyProduct.ps1" -ProductUrl "%URL%" -Password "%~2"
)

if errorlevel 1 (
  echo.
  echo Failed to run script.
  exit /b 1
)

echo.
echo Done.
