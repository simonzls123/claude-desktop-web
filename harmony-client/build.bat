@echo off
chcp 65001 >nul
rem 命令行构建 HAP（未签名）。DevEco Studio 26 默认装在 D:\DevEcoStudio。
set "IDE=D:\DevEcoStudio"
set "DEVECO_SDK_HOME=%IDE%\sdk"
set "JAVA_HOME=%IDE%\jbr"
set "PATH=%IDE%\jbr\bin;%IDE%\tools\node;%PATH%"
cd /d "%~dp0"
call "%IDE%\tools\hvigor\bin\hvigorw.bat" --mode module -p product=default assembleHap --no-daemon %*
echo.
if exist "entry\build\default\outputs\default\*.hap" (
  dir /b "entry\build\default\outputs\default\*.hap"
)
pause
