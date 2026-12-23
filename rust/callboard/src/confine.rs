//! Keeping a path a model sent inside a root (SPEC §9.3).
//!
//! Relative only; resolved, then checked; and the resolved path is what a
//! tool receives, so a tool never joins the raw argument to the root itself.

use std::collections::HashMap;
use std::path::{Component, Path, PathBuf};

use crate::tool::{Refusal, code};

/// The named roots a server's path arguments are confined to.
#[derive(Debug, Clone, Default)]
pub struct Roots {
    roots: HashMap<String, PathBuf>,
}

impl Roots {
    pub fn insert(&mut self, name: &str, directory: &Path) {
        self.roots.insert(name.to_owned(), directory.to_owned());
    }

    pub fn get(&self, name: &str) -> Option<&Path> {
        self.roots.get(name).map(PathBuf::as_path)
    }

    /// `relative` resolved inside the root called `name`.
    pub fn confine(&self, name: &str, relative: &str) -> Result<PathBuf, Refusal> {
        let Some(root) = self.get(name) else {
            return Err(Refusal::new(
                code::INTERNAL,
                &format!("no root named \"{name}\" is set"),
            ));
        };
        confine(root, relative)
    }
}

/// `relative` resolved inside `root`, or a refusal.
///
/// Refused: an empty path, an absolute one, any `..`, and anything that
/// resolves through a link to somewhere outside the root. The path need not
/// exist: its longest existing ancestor is resolved and the rest appended.
pub fn confine(root: &Path, relative: &str) -> Result<PathBuf, Refusal> {
    let outside = |why: &str| {
        Refusal::new(code::PATH_OUTSIDE_ROOT, &format!("\"{relative}\" {why}"))
            .hint("Give a path relative to the root, without \"..\".")
    };
    if relative.is_empty() {
        return Err(outside("is empty"));
    }
    let given = Path::new(relative);
    let mut parts = Vec::new();
    for component in given.components() {
        match component {
            Component::Normal(part) => parts.push(part),
            Component::CurDir => {}
            Component::ParentDir => return Err(outside("contains \"..\"")),
            Component::RootDir | Component::Prefix(_) => return Err(outside("is absolute")),
        }
    }

    let root = root.canonicalize().map_err(|error| {
        Refusal::new(
            code::INTERNAL,
            &format!("the root {} cannot be resolved: {error}", root.display()),
        )
    })?;

    // Resolve as much as exists, so a link anywhere on the way is followed
    // before the check; what does not exist yet cannot be a link.
    let mut resolved = root.clone();
    let mut rest = parts.into_iter();
    for part in rest.by_ref() {
        let next = resolved.join(part);
        match next.canonicalize() {
            Ok(real) => resolved = real,
            Err(_) if next.symlink_metadata().is_ok() => {
                // It exists but does not resolve: a dangling link.
                return Err(outside("goes through a link that leads nowhere"));
            }
            Err(_) => {
                resolved = next;
                break;
            }
        }
        if !resolved.starts_with(&root) {
            return Err(outside("leaves the root through a link"));
        }
    }
    for part in rest {
        resolved.push(part);
    }
    if !resolved.starts_with(&root) {
        return Err(outside("leaves the root"));
    }
    Ok(resolved)
}
