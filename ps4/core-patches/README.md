# ps4/core-patches — the patches this frontend decided, not the ones this console needs

There are two patch trees and a core build applies both, in a fixed order:

| order | tree | what belongs in it |
|---|---|---|
| 1 | `$ORBIS_KIT_DIR/patches/libretro/<core>` | kernel truth and platform absence: a signal context this kernel does not deliver, a 16 KiB page, no `shm_open`, no working POSIX semaphores, executable memory. A standalone build of the same core on this console would need every line. |
| 2 | `ps4/core-patches/<core>` (here) | what **RetroArch** decided: a renderer choice, frame instrumentation, a performance trade, which of the frontend's objects a core's link may use. Nothing here is a fact about the console. |

`ps4/build-cores.sh` resolves tree 1 from `ORBIS_KIT_DIR` and tree 2 from its own directory, resets
the clone, then applies tree 1 and tree 2 in that order. `--patches <dir>` replaces **tree 1 only** —
the frontend's own patches are part of the frontend and are not something a caller opts out of by
pointing the kit's registry somewhere else.

The split happened on 2026-09-19, from the boundary analysis in
`ps4-mesa-docs/docs/PLAN-kit-boundary-20260919.md` §2.2. Seven of the registry's thirty patches had
an `exit-why` that named a product or performance decision, or a report about our GL stack, and those
seven came back here. The file names keep the numbers they had in the single tree, so the gaps in a
series are where a patch stayed in the kit, and a bisect across the split still finds a patch by name.

Each core directory carries a `SERIES` in the same format the kit's registry uses, because the field
that matters is the same one: `upstream-status`, so that a patch upstream has taken is deleted rather
than carried, and `exit`/`exit-why`, so that a line can be asked what it is doing here. `exit: none`
in this tree means what it says — a decision stays a decision, and recording that is also
information.

⚠ **Adding a patch here that is really about the console puts it in the wrong tree.** The test is the
one question: would a standalone build of this core on this console, with no RetroArch anywhere, need
this line byte for byte? If yes it belongs in the kit's registry, where the weekly dry-apply and the
`exit:` route watch it.
