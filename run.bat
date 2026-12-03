@echo off
REM ---------------------------------------------------------------------------
REM Windows launcher: loads the two small LM Studio models + embedder side by side,
REM starts the LM Studio server and the Docker stack, then opens the workbench.
REM Double-click it, or run "run.bat" from a terminal.  Set NO_BROWSER=1 to skip
REM opening the browser.  Stop with: docker compose down
REM ---------------------------------------------------------------------------
setlocal EnableExtensions
cd /d "%~dp0"

REM Model keys (as downloaded in LM Studio) and the identifiers .env refers to.
set "SMALL_KEY=minicpm5-1b"
set "SMALL_ID=eval-minicpm5-1b"
set "BIG_KEY=gemma-4-e4b-it-obliterated"
set "BIG_ID=eval-gemma4-e4b"
set "EMBED_KEY=text-embedding-nomic-embed-text-v1.5"
set "EMBED_ID=text-embedding-nomic-embed-text-v1.5"
set "CTX=8192"

where docker >nul 2>&1 || (echo [x] Docker Desktop is not installed or not on PATH. & goto :fail)
where curl >nul 2>&1 || (echo [x] curl.exe not found ^(ships with Windows 10+^). & goto :fail)
where lms >nul 2>&1 || if exist "%USERPROFILE%\.lmstudio\bin\lms.exe" set "PATH=%USERPROFILE%\.lmstudio\bin;%PATH%"
where lms >nul 2>&1 || (echo [x] LM Studio CLI "lms" not found. Open LM Studio once, then run: %%USERPROFILE%%\.lmstudio\bin\lms bootstrap & goto :fail)

if not exist ".env" (
  copy /y ".env.example" ".env" >nul
  echo [!] Created .env from .env.example - review it, then run this again.
  goto :fail
)

REM --- .env must point the containers at LM Studio and name the two models ----
call :need "AI_BASE_URL=http://host.docker.internal:1234/v1" || goto :fail
call :need "AI_MULTI_MODELS=%SMALL_ID%,%BIG_ID%" || goto :fail
call :need "AI_MODEL=%BIG_ID%" || goto :fail
call :need "AI_EMBEDDING_MODEL=%EMBED_ID%" || goto :fail
call :need "AI_REASONING_EFFORT=none" || goto :fail

REM --- Docker ---------------------------------------------------------------
docker info >nul 2>&1
if errorlevel 1 (
  echo Starting Docker Desktop...
  if exist "%ProgramFiles%\Docker\Docker\Docker Desktop.exe" start "" "%ProgramFiles%\Docker\Docker\Docker Desktop.exe"
  for /l %%i in (1,1,90) do (
    docker info >nul 2>&1 && goto :docker_ok
    timeout /t 2 /nobreak >nul
  )
  echo [x] Docker did not become ready within 180 seconds.
  goto :fail
)
:docker_ok

REM --- LM Studio: both answer models + embedder loaded at once ----------------
echo Loading models into LM Studio (MiniCPM5 1B + Gemma 4 E4B fit together)...
call :load "%SMALL_KEY%" "%SMALL_ID%" --context-length %CTX% || goto :fail
call :load "%BIG_KEY%" "%BIG_ID%" --context-length %CTX% || goto :fail
call :load "%EMBED_KEY%" "%EMBED_ID%" || goto :fail

curl -s --max-time 5 http://127.0.0.1:1234/v1/models >nul 2>&1
if errorlevel 1 lms server start --port 1234
curl -s --fail --max-time 10 http://127.0.0.1:1234/v1/models >nul || (echo [x] LM Studio server is not answering on port 1234. & goto :fail)

REM --- App ------------------------------------------------------------------
echo Building and starting the application...
docker compose up -d --build || goto :fail

call :wait "http://127.0.0.1:8080/healthz" API || goto :fail
call :wait "http://127.0.0.1:8000/healthz" "AI service" || goto :fail
call :wait "http://127.0.0.1:3000/" UI || goto :fail

echo.
echo Ready: http://localhost:3000
echo Sign in with BOOTSTRAP_ADMIN_EMAIL / BOOTSTRAP_ADMIN_PASSWORD from .env.
echo Upload a document, wait for ingestion, then tick "multi-model mode".
echo Logs: docker compose logs -f api ai web    Stop: docker compose down
if not "%NO_BROWSER%"=="1" start "" http://localhost:3000
endlocal & exit /b 0

REM ---------------------------------------------------------------------------
:need
findstr /b /x /c:%1 ".env" >nul 2>&1 && exit /b 0
echo [x] .env must contain the line: %~1
exit /b 1

:load
REM %1 model key, %2 identifier, rest = extra lms args
lms ps | findstr /c:%2 >nul 2>&1 && (echo Already loaded: %~2& exit /b 0)
lms load %1 --identifier %2 --yes %3 %4
if errorlevel 1 (echo [x] Could not load %~1. Download it in LM Studio first.& exit /b 1)
exit /b 0

:wait
echo Waiting for %~2...
for /l %%i in (1,1,120) do (
  curl -s --fail --max-time 3 %1 >nul 2>&1 && exit /b 0
  timeout /t 2 /nobreak >nul
)
echo [x] %~2 did not become ready: %~1
echo     Inspect: docker compose logs --tail=80 api ai web
exit /b 1

:fail
echo.
echo Startup stopped. Fix the message above and run run.bat again.
pause
endlocal & exit /b 1
