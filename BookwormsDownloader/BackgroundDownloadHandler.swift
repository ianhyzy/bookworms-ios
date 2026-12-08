import BackgroundAssets
import ExtensionFoundation
import StoreKit

/// Apple-hosted managed Background Assets extension for Bookworms on Mac.
///
/// The spine model asset pack uses an `onDemand` download policy, so the system never downloads it
/// automatically at install time; the Mac app fetches it on demand via `AssetPackManager` when the
/// reader chooses **Bookworms** in **Settings > Design Model**.
@main
struct BackgroundDownloadHandler: StoreDownloaderExtension {
    func shouldDownload(_ assetPack: AssetPack) -> Bool {
        true
    }
}
