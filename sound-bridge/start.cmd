@echo off
cd /d "%~dp0"
if not exist "node_modules" (
  echo Instalando dependencias de Stickers Sound Bridge...
  call npm install
)
node server.js
pause
