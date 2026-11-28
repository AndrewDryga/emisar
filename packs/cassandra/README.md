# cassandra

Cassandra operations — read-only inspection (nodetool + cqlsh), the effective
runtime configuration, the limits a node accepts without a restart, plus
risk-tiered maintenance and node-lifecycle actions. Reads that return stored
application data are `high`; the switches that cut a node out of service are
`critical`, so account policy denies them until an operator opts in.

A representative sample below — run `emisar pack info cassandra` for the full,
current list.

| ID                                          | Mutation        | Risk     |
| ------------------------------------------- | --------------- | -------- |
| `cassandra.nodetool_status`                 | none            | low      |
| `cassandra.nodetool_tpstats`                | none            | low      |
| `cassandra.nodetool_compactionstats`        | none            | low      |
| `cassandra.nodetool_tablestats`             | none            | low      |
| `cassandra.nodetool_getstreamthroughput`    | none            | low      |
| `cassandra.cqlsh_settings`                  | none            | medium   |
| `cassandra.nodetool_setinterdcstreamthroughput` | node_config | medium   |
| `cassandra.cqlsh_select_by_key`             | none            | high     |
| `cassandra.nodetool_repair`                 | cluster_state   | high     |
| `cassandra.nodetool_disablebinary`          | node_state      | critical |
| `cassandra.analyze_disk_pressure`           | none            | low      |

Runbooks that orchestrate these actions (e.g., a Cassandra repair advisor)
live in the cloud control plane, not in this pack. The runner's role is to
expose the actions truthfully and execute them safely; multi-step workflows
are composed and executed cloud-side.

## Experiment with a startup flag

Set `CASSANDRA_TUNING_VALUES` in the runner environment and include it in
`execution.inherit_env`. Each name maps to the non-secret scalar values that
this node can use. For example, a Cassandra 5 canary might declare

```json
{"trickle_fsync":[false,true],"concurrent_reads":[16,32,64],"read_request_timeout":["5s","8s"]}
```

Choose setting names and values supported by the installed Cassandra version.
Include the current value so the agent can roll back. The editor checks the
delegated choices and YAML structure. Cassandra validates the setting at boot.

Call `cassandra.set_startup_flag` with
`{"setting":"concurrent_reads","value":"64"}`. The result records the previous
on-disk value. For a previously omitted setting, `"@default"` removes the
pack-added override. A matching on-disk value can still be pending a restart.

Before restarting, check replica availability, repair and compaction activity.
Call `cassandra.restart_service` with `{}` on the same canary. It targets
`cassandra.service` and its own high-risk policy and host grant
apply. Wait for the node to return to UN in `cassandra.nodetool_status` and
check `cassandra.cqlsh_settings` filtered to the flag against the same node.
The CQL role needs SELECT on `system_views.settings` for effective-value
verification. A successful file edit proves only the value on disk.

To roll back, set the recorded previous value and repeat the restart and
verification. Put the chosen value in the managed Cassandra template before
rolling it out to additional nodes.
