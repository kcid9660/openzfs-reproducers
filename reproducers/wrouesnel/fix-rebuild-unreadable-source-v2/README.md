# wrouesnel/fix-rebuild-unreadable-source-v2

A sequential rebuild ("zpool attach -s" / "zpool replace -s", or a hot spare)
reads whole segments with no checksum.  On master it can copy stale data over
the only good copy, in two ways, and report no errors:

- **Part A** ([openzfs/zfs#19922](https://github.com/openzfs/zfs/issues/19922)):
  the old drive's reads fail.  The mirror falls back to the new drive, which
  has no data yet, and writes that back over the old drive.  A rebuild that
  does count errors still empties the new drive's DTL, so "zpool detach" of
  the old drive is accepted.
- **Part B** ([openzfs/zfs#20247](https://github.com/openzfs/zfs/issues/20247),
  reported with a patch and test by @ahrens): the old drive fails writes
  while the rebuild is paused, so blocks written then are only on the new
  drive (here a hot spare).  The rebuild then copies the old drive's stale
  blocks over them, and the scrub after it can't repair them.

Branch [fix-rebuild-unreadable-source-v2](https://github.com/wrouesnel/zfs/tree/fix-rebuild-unreadable-source-v2)
(PR [#19970](https://github.com/openzfs/zfs/pull/19970)) on openzfs/zfs master
7fbaf97bc6: our ZTS test (replacement/rebuild_unreadable_source), our two
fixes (vdev_mirror: no last-resort fallback to a child missing the data for a
rebuild read; vdev: no DTL excision after a rebuild with errors, in the form
from #20247), then @ahrens's test (replacement/rebuild_failed_writes) and his
vdev_mirror fix (rebuild from a child that missed writes only if every child
it repairs missed the same txgs).

The break is the branch's first commit (master + our test; both triggers
present), the fix its head.  Each part prints `zpool status -v` at every step.
