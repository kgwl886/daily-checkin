@echo off
rem Start the daily-checkin dashboard (opens http://127.0.0.1:9420 automatically)
cd /d "%~dp0"
node server.js
