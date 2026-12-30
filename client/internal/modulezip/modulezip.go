// Package modulezip has one test: that this module can be packaged.
//
// A program that depends on the client fetches it as a module zip, at a tag or
// at a commit, and Go makes that zip only from a tree whose every file it
// accepts: no name that some file system reserves or cannot hold, no two names
// that differ only in case, nothing over its size limits. A tree it refuses
// cannot be fetched at all, whatever is tagged.
package modulezip
