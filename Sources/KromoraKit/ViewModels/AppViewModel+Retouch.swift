extension AppViewModel {
    /// Lets a retouch gesture notice that its photo was replaced before the new source arrived.
    var retouchDocumentID: PhotoAssetID? { activeAssetID }
}
