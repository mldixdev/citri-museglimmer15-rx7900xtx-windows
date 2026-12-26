@echo off
rem Starts the server and opens the chat in the browser. See README.txt
title Citri - Muse Glimmer 1.5
setlocal
set CITRI_PAUSE=1
rem Without "call", which would read this line twice: the name of the folder may
rem have a percent sign or a caret.
"%~dp0citri.cmd" --listen --open %*
