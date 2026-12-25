@echo off
rem Runs Citri with the Ruby of this folder. See README.txt, or: citri.cmd --help
setlocal
rem Settings for another Ruby would load its libraries instead.
set RUBYOPT=
set RUBYLIB=
set GEM_HOME=
set GEM_PATH=
set BUNDLE_GEMFILE=
rem Not core\bin\citri: Ruby takes the name of a program in the console's code
rem page, which may lack letters of this folder's name.
"%~dp0ruby\bin\ruby.exe" -I "%~dp0core\lib" -r citri/launcher -e "Citri::Launcher.main(ARGV)" -- -I "%~dp0engine\lib" -e MuseGlimmer15/RX7900XTX %*
exit /b %errorlevel%
