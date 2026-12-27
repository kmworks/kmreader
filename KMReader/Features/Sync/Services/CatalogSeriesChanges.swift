/// Book pages commit individually. Their parents still need reconciliation
/// even when a later page fails or the scan restarts with another snapshot.
actor CatalogSeriesChanges {
  private var ids = Set<String>()

  func include(_ changed: Set<String>) {
    ids.formUnion(changed)
  }

  func resolved(_ id: String) {
    ids.remove(id)
  }

  func refresh(session: InstanceSession) async {
    guard !ids.isEmpty, session.isActive else { return }
    guard let snapshot = try? await ProgressSyncService.shared.catalogSnapshot(session: session) else { return }
    await SyncService.refreshSeriesProgress(ids, snapshot: snapshot)
  }
}
