# refreshAcquia for macOS — 1.0.0

Native SwiftUI desktop app for refreshing Drupal multisite projects from
Acquia Cloud Platform into DDEV. DDEV, and an existing GitHub checkout using docroot/sites/<site>.

## Adding alias to .zshrc

echo 'alias refreshAcquia="open \"$HOME/Sites/refreshAcquia/refreshAcquia.app\""' >> ~/.zshrc
### Terminal
source ~/.zshrc


## Prerequisites and credentials

Install/start Rancher Desktop and DDEV. Register your SSH public key in
Acquia Account Settings > SSH Keys. You can use the credentials and
configuration you already created.

In your Mac's ~/.ddev/global_config.yaml, merge these entries into its
existing web_environment list (do not create a duplicate YAML key):

    web_environment:
      - ACQUIA_API_KEY=YOUR_API_KEY
      - ACQUIA_API_SECRET=YOUR_API_SECRET

For better isolation when using one project, place those two entries
in that project's .ddev/config.local.yaml instead. In the project-local
configuration, also set the exact environment alias:

    web_environment:
      - ACQUIA_ENVIRONMENT_ID=myapp.dev

If using project-local credentials, combine all three entries under one
web_environment key. Protect credential-bearing files with chmod 600
and verify they are NOT tracked by Git. Do not paste tokens into the
application or logs. The app does not store or display API secrets. DDEV
configuration stores these credentials in plaintext; ensure local
storage is permitted by your organization's security policy.

Start or restart DDEV after edits using the app or Terminal. In Terminal
inside your project run:

    ddev restart
    
    then type
    
    ddev auth ssh

This can prompt for SSH key authentication and is intentionally manual.
The app has an Open project in Terminal button for this step.

## App workflow

1. Choose the root directory of your existing Drupal GitHub repository.
   The app detects sites with settings.php in docroot/sites.
2. Confirm the expected Acquia environment (e.g. your actual app.dev).
   This field does not modify YAML. The refresh engine fails before
   local import if the running DDEV environment differs.
3. Click List Acquia databases to show remote database names. Enter
   each actual remote name and its distinct local database name.
   The default Drupal site commonly uses local db; other site names
   are suggested, not assumed to be correct.
4. Ensure each local Drupal settings.php selects its mapped local
   database when running in DDEV (host db, username db, password db,
   port 3306). Ensure local hostnames resolve the correct multisite.
   The app will not edit your Drupal configuration or hostnames.
5. Click Save mappings, then Preview mappings. Choose All mapped sites
   or a specific site, and database + public files, databases only,
   or public files only.
6. Click Refresh local data and confirm the destructive local operation.
   Wait for completion. The activity log shows progress and errors.
7. Rebuild cache for each site after verifying its local URI/database:

       ddev drush --uri=https://your-local-site.ddev.site status
       ddev drush --uri=https://your-local-site.ddev.site cr

## Run 
```
ddev composer install manually
```

## Local files

The app uses the original compatible .ddev/acquia-sites.local.csv map.
It reads existing mappings when opening the project, writes only when
Save/Preview/Refresh is selected, and detects missing site directories
when requested. It installs a separate read-only refresh engine in
.ddev/.refresh-acquia/engine.sh so it does not overwrite your existing
.ddev/commands/host/acquia-refresh. It adds local Git exclude patterns
for configuration, mappings, downloaded archives and its engine, verifies
they are untracked and ignored, and refuses unsafe paths.

Temporary database archives are staged under .ddev/.downloads in the
selected local project, validated, and removed on normal exit. If the
application or container crashes, check that directory for leftover
private backups and remove them according to your organization's policy.

## Safety and scope

- Uses existing completed Acquia database backups and public files.
- Downloads only; does not push, remotely restore, create a cloud
  backup, or deploy code.
- Takes a local DDEV database snapshot before imports. Back up local
  public files separately. A failed refresh may be partially complete.
- Refuses duplicate database mappings and obvious database-selection or
  management statements in SQL dumps. Standard single-database Acquia
  gzip dumps only.
- Database imports are not sanitized. Use only approved development
  data; disable outbound integrations in local Drupal.
- Private files, shared databases, symlinked sites, and Acquia Cloud
  Site Factory are not supported.
- The app logs command output in memory and does not retain it between
  launches. Treat logs as private; avoid sharing output with secrets.
- Keep the app running until operations complete. It intentionally has
  no kill button because interrupting an import can leave partial changes.
- If DDEV prompts for SSH, Git, or interactive authentication, use
  Terminal first. The app runs commands without a terminal and does not
  accept credentials through its log.
- To restore local databases, use ddev snapshot --list and
  ddev snapshot restore SNAPSHOT_NAME. This affects the local DB server,
  not Acquia Cloud.
