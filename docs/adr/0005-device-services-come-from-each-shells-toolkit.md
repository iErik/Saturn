# Device Services come from each Shell's toolkit

Audio, network, Bluetooth, battery and a laptop's backlight come to each Shell from its own toolkit, not from saturnctl. Pleamar has built-in services for all of them (PipeWire/PulseAudio, NetworkManager or iwd, BlueZ, `/sys/class/power_supply`, `/sys/class/backlight`), and Quickshell has native modules for the same things. saturnctl stays the only source of the **Compositor Model** (so rule 1, "only Compositor Backends know about Compositors", is unchanged) and of system stats. This partly reverses the earlier wording in `docs/architecture.md` and `CONTEXT.md`, which said every Service comes from the Daemon.

The brightness of external monitors over DDC/CI has no toolkit service in either Shell. For now the Pleamar Shell's logic runs `ddcutil` itself. It can move into saturnctl when the Quickshell Shell needs it too.

## Considered Options

- **Everything shared in saturnctl**, as first planned: one implementation for both Shells. Rejected for now: it means PipeWire and D-Bus clients (NetworkManager, BlueZ) written in Odin before the first bar exists, re-implementing what both toolkits already do well.

## Consequences

- The two Shells may differ slightly in how they report the same device. That is accepted, as duplication between Themes is.
- A device feature that neither toolkit has, or that both Shells need to behave identically, still belongs in saturnctl. DDC brightness is the first candidate.
