' 后台静默启动 Claude 桌面 Web 桥（无窗口），日志写到 bridge.log
Set fso = CreateObject("Scripting.FileSystemObject")
base = fso.GetParentFolderName(WScript.ScriptFullName)
Set sh = CreateObject("WScript.Shell")
sh.CurrentDirectory = base
cmd = "cmd /c py -3.14 -u """ & base & "\bridge.py"" >> """ & base & "\bridge.log"" 2>&1"
sh.Run cmd, 0, False
