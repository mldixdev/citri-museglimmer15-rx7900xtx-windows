@echo off
rem Starts the server and opens the chat in the browser. See README.txt
title Citri - Muse Glimmer 1.5
call "%~dp0citri.cmd" --listen --open %*
if errorlevel 1 pause
