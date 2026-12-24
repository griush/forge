@echo off
rem Like build.sh, for Windows. See there for what each option is for.
rem Usage: build.bat
rem        build.bat test
setlocal
cd /d "%~dp0"

if "%~1"=="test" (
	if not exist build mkdir build
	odin test input -collection:forge=. -out:build/input_test.exe -vet -strict-style
	exit /b
)

if not "%~1"=="" (
	echo unknown argument: %~1
	exit /b 1
)

for %%s in (debug_ui\debug_ui debug_draw\debug_draw) do (
	slangc %%s.slang -o %%s.spv -I gpu -target spirv -profile spirv_1_6 ^
		-fvk-use-entrypoint-name -fvk-use-scalar-layout -matrix-layout-column-major ^
		-warnings-as-errors all -warnings-disable 41012 || exit /b 1
)
exit /b 0
