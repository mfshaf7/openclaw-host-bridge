---
security_evidence:
  review_areas: [runtime]
  findings: []
  risks: []
  workstreams: [WS-006]
---

# Reduce Windows monitor traffic and verify Ollama recovery

## Summary

- Date: 2026-12-15
- Environment: local Windows and WSL Platform-Core
- Severity: high
- Landing Unit Decision: `feature_single_landing_unit` for monitor maintenance

## Classification

Operator-approved host maintenance. Keep normal Windows readings and recover
Ollama routes with less idle activity.

## Ownership

Host Bridge owns the monitor. Platform owns the existing host task, firewall
and proxy configuration. Security references include the Host Control domain
and the 2026-04-18 OpenClaw Host Bridge baseline in security-architecture.

## Root Cause

The installed extension entered WSL as root every snapshot and could accept
a nonzero native exit as success. API return alone could request bootstrap.
The repository lacked this watchdog. Repeated relay creation coincided with
low contiguous memory. The failing requests' exact parent remains unproven.

## Source Changes

This revision keeps the original launcher and snapshot schema, checks the
route less often, bounds native calls and separates verified failures from
unavailable evidence. Probe before changing aliases or requesting the
existing task. Preserve unrelated aliases and avoid workload restarts.

## Artifact And Deployment Evidence

The deployment unit is the committed Windows monitor script. The local
installation retains its launcher. The operator procedure records promotion
and rollback checks. No image, chart or scheduled task change is required.

## Live Verification

Windows PowerShell 5.1 and the embedded Linux program reached the installed
WSL and active gateway routes. A failed command printing a positive result
was classified as unknown. Isolated tests covered retries, busy tasks,
suspended deployments, rollback and conditional DNS updates. No live outage
was induced. Controlled tests do not prove recovery under a real fault.

## Follow-Up

Check the deployed hash, single process, live status freshness and relay
cadence. Observe the next real recovery. Record any persistent memory policy
separately after evaluating the trial.
