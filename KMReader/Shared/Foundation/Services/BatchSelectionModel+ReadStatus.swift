extension BatchSelectionModel {
  func mark(_ operation: ReadStatusOperation, completed: Bool, session: InstanceSession) async {
    let ids = selectedIdsInDisplayOrder
    guard !ids.isEmpty, !controller.isRunning else { return }
    let outcome = await operation.run(ids: ids, completed: completed, session: session, using: controller)
    finish(Set(outcome.failed))
  }
}
