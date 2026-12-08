# Changelog

<!-- Add a "## [x.y.z] - date" section before pushing the matching vx.y.z tag. The publish
     workflow posts that section as the RedGuides update note. Keep each bullet on one line. -->

## [1.0.0] - 2026-12-08

### Added

- Initial release: real-time quest and task objective sync across all boxed toons via MQ2 Actors.
- Reads task titles from the Task Window UI (TASK_TaskList col 3) so that T-type solo tasks (invisible to the Task TLO until MQ2 bug #1058 is fixed) are included.
- Window-based objective fallback: selects the task row in TaskWnd and reads TASK_TaskElementList so T-type objectives appear in the comparison table.
- ImGui overlay: shared-quest picker, per-toon objective status table, stale-peer indicator, group member footer.
- Broadcast and Reload buttons; auto-broadcast on new peer join and on a 10-second heartbeat.
