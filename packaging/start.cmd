@echo off
rem Starts the server and opens the chat in the browser. See README.txt
title Citri - Muse Glimmer 1.5
setlocal
set CITRI_PAUSE=1
rem Explorer runs a file inside a zip from a folder where it is alone.
if not exist "%~dp0citri.cmd" goto alone
rem Without "call", which would read this line twice: the name of the folder may
rem have a percent sign or a caret. It does not come back.
"%~dp0citri.cmd" --listen --open %*

:alone
echo citri: this file needs those that come with it. Right-click on the zip file,
echo choose "Extract All", and open start.cmd in the new folder.
pause
exit /b 1
