//! Who is using Callboard. Every name a product needs is derived from this
//! one value, so that no product's name is written anywhere in the kit.

/// The one value from which every product-specific name is derived.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct Product {
    /// As a person reads it: "Example".
    pub name: String,
    /// The executable a host launches, and the prefix of every tool: "example".
    pub command: String,
    /// Every environment variable the product reads starts with this and an
    /// underscore: "EXAMPLE".
    pub environment_prefix: String,
}

impl Product {
    pub fn new(name: &str, command: &str, environment_prefix: &str) -> Self {
        Self {
            name: name.to_owned(),
            command: command.to_owned(),
            environment_prefix: environment_prefix.to_owned(),
        }
    }

    /// `<PREFIX>_<suffix>`.
    pub fn environment_variable(&self, suffix: &str) -> String {
        format!("{}_{}", self.environment_prefix, suffix)
    }

    /// What every tool's name must start with: `example_`.
    pub fn tool_prefix(&self) -> String {
        format!("{}_", self.command)
    }
}
