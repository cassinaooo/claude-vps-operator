Destroy and recreate the VPS VM, then run the health battery.

Run these steps in order:

1. Run /destroy-vps
2. Run /create-vps (handles bootstrap polling and credential check)
3. Run /perform-vps-env-test

Report the battery results at the end. If /create-vps determined that /login is needed, wait for user confirmation before running the battery.
