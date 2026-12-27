package selfupdate

// releaseKeys is every key a release of the client may be signed with: each
// entry the standard base64 of a 32-byte ed25519 public key. A manifest signed
// by any one of them is a release.
//
// It is a list so that a key can be replaced. The next key is added here one
// release before anything is signed with it, so every client that could be
// asked to install that release already trusts it; the old key leaves the list
// once no supported client is left that needs it.
//
// It is empty: no release key exists yet. A build with an empty list cannot
// verify an update and `6net update` refuses to install one. client/README.md,
// "Signing the update manifest", is how the owner makes the first key and
// where its private half goes. No private key belongs in this repository.
var releaseKeys = []string{}
