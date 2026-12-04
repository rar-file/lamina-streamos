# update.ps1: run by Lamina Host's self-update (lamina-hostlink, as SYSTEM) after the new files are in
# place and before the services start again; settings a new version needs go here (idempotent).
param([string]$Install, [string]$Data, [string]$From)
$ErrorActionPreference = 'Continue'
"update.ps1: from v$From to v$((Get-Content (Join-Path $Install 'VERSION')).Trim())"
