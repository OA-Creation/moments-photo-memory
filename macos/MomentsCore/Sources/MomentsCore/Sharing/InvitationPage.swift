// high-risk: sharing: the address that carries the one-time invitation
import Foundation

/// The web page a chat app opens from the invitation card's code. It says how
/// to get into Moments and has a button that is the iCloud link itself.
///
/// The invitation goes after `#`: a browser keeps that part to itself, so the
/// page's host never receives it.
public enum InvitationPage {
    /// `web/index.html` on this repository's GitHub Pages (the owner's choice,
    /// 2026-12-29). Cards already sent hold it, and GitHub redirects nothing:
    /// never change it, nor rename or move the repository.
    /// With nil here, a card's code holds the iCloud link itself.
    public static let address: URL? = URL(string: "https://oa-creation.github.io/moments-photo-memory/")

    /// The page's address with the invitation in it, or nil when `invitation`
    /// is not an iCloud share link in the one form the page accepts. Only the
    /// link's token goes in: a shorter code reads better in a small picture,
    /// and the share's title, which iCloud puts after `#`, stays out.
    public static func link(for invitation: URL, page: URL) -> URL? {
        guard let token = token(in: invitation),
              var parts = URLComponents(url: page, resolvingAgainstBaseURL: false),
              parts.scheme == "https", parts.host?.isEmpty == false, parts.fragment == nil else { return nil }
        parts.fragment = token
        return parts.url
    }

    /// The token of `https://www.icloud.com/share/<token>`.
    static func token(in invitation: URL) -> String? {
        guard let parts = URLComponents(url: invitation, resolvingAgainstBaseURL: false),
              parts.scheme == "https", parts.host == "www.icloud.com",
              parts.user == nil, parts.password == nil, parts.port == nil, parts.query == nil else { return nil }
        let folder = "/share/"
        guard parts.percentEncodedPath.hasPrefix(folder) else { return nil }
        let token = String(parts.percentEncodedPath.dropFirst(folder.count))
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-")
        guard !token.isEmpty, token.unicodeScalars.allSatisfy(allowed.contains) else { return nil }
        return token
    }
}
