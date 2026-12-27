/// Book pages commit individually. Their parents still need reconciliation
/// even when a later page fails or the scan restarts with another snapshot.
actor CatalogSeriesChanges {
  private var ids = Set<String>()

  func record(affected: Set<String>, resolved: Set<String>) {
    ids.formUnion(affected)
    ids.subtract(resolved)
  }

  func refresh(session: InstanceSession) async {
    guard !ids.isEmpty, session.isActive else { return }
    await SyncService.refreshSeriesProgress(ids, session: session)
  }
}
