//! Inline small-parent storage for [`DagNode`](super::DagNode) holding up to two [`NodeId`]
//! parents without heap allocation.

use core::fmt;
use core::ops::Deref;
use serde::de::{SeqAccess, Visitor};
use serde::{Deserialize, Deserializer, Serialize, Serializer};

use super::NodeId;

#[derive(Clone)]
enum NodeParentsInner {
    Empty,
    One([NodeId; 1]),
    Two([NodeId; 2]),
    Many(Vec<NodeId>),
}

/// Inline-first parent list for [`DagNode`](super::DagNode): stores 0, 1, or 2 parents inline
/// without heap allocation and spills to a `Vec` only for 3+ parents.
#[derive(Clone)]
pub struct NodeParents(NodeParentsInner);

impl NodeParents {
    /// Creates an empty parent list with zero heap allocation.
    #[must_use]
    #[inline]
    pub const fn empty() -> Self {
        Self(NodeParentsInner::Empty)
    }

    /// Creates a single-parent list inline with zero heap allocation.
    #[must_use]
    #[inline]
    pub const fn one(parent: NodeId) -> Self {
        Self(NodeParentsInner::One([parent]))
    }

    /// Creates a two-parent list inline with zero heap allocation.
    #[must_use]
    #[inline]
    pub const fn two(first: NodeId, second: NodeId) -> Self {
        Self(NodeParentsInner::Two([first, second]))
    }

    /// Returns the parent [`NodeId`] slice.
    #[must_use]
    #[inline]
    pub fn as_slice(&self) -> &[NodeId] {
        match &self.0 {
            NodeParentsInner::Empty => &[],
            NodeParentsInner::One(ids) => ids.as_slice(),
            NodeParentsInner::Two(ids) => ids.as_slice(),
            NodeParentsInner::Many(ids) => ids.as_slice(),
        }
    }

    /// Appends a parent [`NodeId`], staying inline up to 2 parents.
    pub fn push(&mut self, parent: NodeId) {
        match &mut self.0 {
            NodeParentsInner::Empty => self.0 = NodeParentsInner::One([parent]),
            NodeParentsInner::One([first]) => self.0 = NodeParentsInner::Two([*first, parent]),
            NodeParentsInner::Two([first, second]) => {
                self.0 = NodeParentsInner::Many(vec![*first, *second, parent]);
            }
            NodeParentsInner::Many(ids) => ids.push(parent),
        }
    }
}

impl Default for NodeParents {
    #[inline]
    fn default() -> Self {
        Self::empty()
    }
}

impl Deref for NodeParents {
    type Target = [NodeId];

    #[inline]
    fn deref(&self) -> &Self::Target {
        self.as_slice()
    }
}

impl AsRef<[NodeId]> for NodeParents {
    #[inline]
    fn as_ref(&self) -> &[NodeId] {
        self.as_slice()
    }
}

impl fmt::Debug for NodeParents {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_list().entries(self.as_slice()).finish()
    }
}

impl PartialEq for NodeParents {
    #[inline]
    fn eq(&self, other: &Self) -> bool {
        self.as_slice() == other.as_slice()
    }
}

impl Eq for NodeParents {}

impl PartialEq<[NodeId]> for NodeParents {
    #[inline]
    fn eq(&self, other: &[NodeId]) -> bool {
        self.as_slice() == other
    }
}

impl PartialEq<Vec<NodeId>> for NodeParents {
    #[inline]
    fn eq(&self, other: &Vec<NodeId>) -> bool {
        self.as_slice() == other.as_slice()
    }
}

impl From<Vec<NodeId>> for NodeParents {
    fn from(mut parents: Vec<NodeId>) -> Self {
        match parents.len() {
            0 => Self::empty(),
            1 => parents.pop().map_or_else(Self::empty, Self::one),
            2 => {
                if let (Some(second), Some(first)) = (parents.pop(), parents.pop()) {
                    Self::two(first, second)
                } else {
                    Self::empty()
                }
            }
            _ => Self(NodeParentsInner::Many(parents)),
        }
    }
}

impl From<&[NodeId]> for NodeParents {
    fn from(parents: &[NodeId]) -> Self {
        match parents {
            [] => Self::empty(),
            [p0] => Self::one(*p0),
            [p0, p1] => Self::two(*p0, *p1),
            many => Self(NodeParentsInner::Many(many.to_vec())),
        }
    }
}

impl FromIterator<NodeId> for NodeParents {
    fn from_iter<T: IntoIterator<Item = NodeId>>(iter: T) -> Self {
        let mut out = Self::empty();
        for id in iter {
            out.push(id);
        }
        out
    }
}

impl Extend<NodeId> for NodeParents {
    fn extend<T: IntoIterator<Item = NodeId>>(&mut self, iter: T) {
        for id in iter {
            self.push(id);
        }
    }
}

impl<'a> IntoIterator for &'a NodeParents {
    type Item = &'a NodeId;
    type IntoIter = core::slice::Iter<'a, NodeId>;

    #[inline]
    fn into_iter(self) -> Self::IntoIter {
        self.as_slice().iter()
    }
}

impl Serialize for NodeParents {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.collect_seq(self.as_slice())
    }
}

impl<'de> Deserialize<'de> for NodeParents {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct NodeParentsVisitor;

        impl<'de> Visitor<'de> for NodeParentsVisitor {
            type Value = NodeParents;

            fn expecting(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
                formatter.write_str("a sequence of NodeId digests")
            }

            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                let mut parents = NodeParents::empty();
                while let Some(id) = seq.next_element::<NodeId>()? {
                    parents.push(id);
                }
                Ok(parents)
            }
        }

        deserializer.deserialize_seq(NodeParentsVisitor)
    }
}
