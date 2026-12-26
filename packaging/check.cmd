@echo off
rem Checks the server that start.cmd has started, which takes a few minutes.
rem "check.cmd soak" keeps it busy for an hour, and "check.cmd speed --text FOLDER"
rem measures how fast it is, with a folder of source code. See README.txt
setlocal
rem As in citri.cmd.
set RUBYOPT=
set RUBYLIB=
set BUNDLE_GEMFILE=
set "GEM_HOME=%~dp0ruby\lib\ruby\gems\3.4.0"
set "GEM_PATH=%GEM_HOME%"
"%~dp0ruby\bin\ruby.exe" -I "%~dp0engine\checks" -r run -e "run_check(ARGV)" -- %*
set CITRI_EXIT=%errorlevel%
rem After a double-click, the window would close with the results.
if "%~1"=="" pause
exit /b %CITRI_EXIT%
