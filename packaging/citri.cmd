@echo off
rem Runs Citri with the Ruby of this folder. See README.txt, or: citri.cmd --help
setlocal
rem Settings for another Ruby, and this user's own gems, would load other
rem libraries instead.
set RUBYOPT=
set RUBYLIB=
set BUNDLE_GEMFILE=
set "GEM_HOME=%~dp0ruby\lib\ruby\gems\3.4.0"
set "GEM_PATH=%GEM_HOME%"
rem Not core\bin\citri: Ruby takes the name of a program in the console's code
rem page, which may lack letters of this folder's name.
"%~dp0ruby\bin\ruby.exe" -I "%~dp0core\lib" -r citri/launcher -e "Citri::Launcher.main(ARGV)" -- -I "%~dp0engine\lib" -e MuseGlimmer15/RX7900XTX %*
set CITRI_EXIT=%errorlevel%
if %CITRI_EXIT% lss 0 echo citri: the program stopped on its own, with code %CITRI_EXIT%. Please report it with the text above.
rem start.cmd keeps its window open to be read.
if defined CITRI_PAUSE if not %CITRI_EXIT%==0 pause
exit /b %CITRI_EXIT%
