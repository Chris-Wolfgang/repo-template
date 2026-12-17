type: internal

`security-alerts.ps1` now fails the nightly run when an alert listing fails unexpectedly (expired or denied `SECURITY_ALERTS_TOKEN`, 401, rate limit, 5xx, network error) after retrying the transient ones (5xx, rate limit, network error) up to three attempts with a capped backoff; only a 404 or a 403 with no token configured stays a notice. A failed secret-scanning locations lookup is now reported as a warning.
