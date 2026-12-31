@echo off
chcp 65001 >nul
cd /d "%~dp0"
rem 优先用 Python 3.14（pythoncore 安装，Windows 防火墙已有放行规则）；没有则回退到 PATH 里的 python
py -3.14 --version >nul 2>nul
if %errorlevel%==0 (
  py -3.14 -u bridge.py
) else (
  python -u bridge.py
)
echo.
pause
