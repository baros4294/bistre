//! Sequence, tuple, map, and struct compound serializers for canonical JSON output.

use std::collections::BTreeMap;

use serde::ser::{
    Serialize, SerializeMap, SerializeSeq, SerializeStruct, SerializeStructVariant, SerializeTuple,
    SerializeTupleStruct, SerializeTupleVariant,
};

use super::map_key::CanonicalMapKeySerializer;
use super::{CanonicalSerError, write_canonical_json_value, write_json_primitive};

pub(super) struct CanonicalSeqSerializer<'a> {
    out: &'a mut Vec<u8>,
    first: bool,
    closing: &'static [u8],
}

impl<'a> CanonicalSeqSerializer<'a> {
    pub(super) const fn new(out: &'a mut Vec<u8>, closing: &'static [u8]) -> Self {
        Self {
            out,
            first: true,
            closing,
        }
    }

    fn write_elem<T: ?Sized + Serialize>(&mut self, value: &T) -> Result<(), CanonicalSerError> {
        if !self.first {
            self.out.push(b',');
        }
        self.first = false;
        write_canonical_json_value(value, self.out)
    }

    fn finish(self) {
        self.out.extend_from_slice(self.closing);
    }
}

impl SerializeSeq for CanonicalSeqSerializer<'_> {
    type Ok = ();
    type Error = CanonicalSerError;

    fn serialize_element<T: ?Sized + Serialize>(&mut self, value: &T) -> Result<(), Self::Error> {
        self.write_elem(value)
    }

    fn end(self) -> Result<(), Self::Error> {
        self.finish();
        Ok(())
    }
}

impl SerializeTuple for CanonicalSeqSerializer<'_> {
    type Ok = ();
    type Error = CanonicalSerError;

    fn serialize_element<T: ?Sized + Serialize>(&mut self, value: &T) -> Result<(), Self::Error> {
        self.write_elem(value)
    }

    fn end(self) -> Result<(), Self::Error> {
        self.finish();
        Ok(())
    }
}

impl SerializeTupleStruct for CanonicalSeqSerializer<'_> {
    type Ok = ();
    type Error = CanonicalSerError;

    fn serialize_field<T: ?Sized + Serialize>(&mut self, value: &T) -> Result<(), Self::Error> {
        self.write_elem(value)
    }

    fn end(self) -> Result<(), Self::Error> {
        self.finish();
        Ok(())
    }
}

impl SerializeTupleVariant for CanonicalSeqSerializer<'_> {
    type Ok = ();
    type Error = CanonicalSerError;

    fn serialize_field<T: ?Sized + Serialize>(&mut self, value: &T) -> Result<(), Self::Error> {
        self.write_elem(value)
    }

    fn end(self) -> Result<(), Self::Error> {
        self.finish();
        Ok(())
    }
}

pub(super) struct CanonicalMapSerializer<'a> {
    out: &'a mut Vec<u8>,
    entries: BTreeMap<String, Vec<u8>>,
    pending_key: Option<String>,
    variant: Option<&'static str>,
}

impl<'a> CanonicalMapSerializer<'a> {
    pub(super) const fn new(out: &'a mut Vec<u8>, variant: Option<&'static str>) -> Self {
        Self {
            out,
            entries: BTreeMap::new(),
            pending_key: None,
            variant,
        }
    }

    fn insert_entry<T: ?Sized + Serialize>(
        &mut self,
        key: String,
        value: &T,
    ) -> Result<(), CanonicalSerError> {
        let mut encoded = Vec::new();
        write_canonical_json_value(value, &mut encoded)?;
        self.entries.insert(key, encoded);
        Ok(())
    }

    fn finish(self) -> Result<(), CanonicalSerError> {
        if let Some(variant) = self.variant {
            self.out.push(b'{');
            write_json_primitive(self.out, variant)?;
            self.out.push(b':');
        }
        self.out.push(b'{');
        for (idx, (key, val)) in self.entries.into_iter().enumerate() {
            if idx > 0 {
                self.out.push(b',');
            }
            write_json_primitive(self.out, &key)?;
            self.out.push(b':');
            self.out.extend_from_slice(&val);
        }
        self.out.push(b'}');
        if self.variant.is_some() {
            self.out.push(b'}');
        }
        Ok(())
    }
}

impl SerializeMap for CanonicalMapSerializer<'_> {
    type Ok = ();
    type Error = CanonicalSerError;

    fn serialize_key<T: ?Sized + Serialize>(&mut self, key: &T) -> Result<(), Self::Error> {
        self.pending_key = Some(key.serialize(CanonicalMapKeySerializer)?);
        Ok(())
    }

    fn serialize_value<T: ?Sized + Serialize>(&mut self, value: &T) -> Result<(), Self::Error> {
        let Some(key) = self.pending_key.take() else {
            return Err(CanonicalSerError("serialize_value without key".to_owned()));
        };
        self.insert_entry(key, value)
    }

    fn serialize_entry<K: ?Sized + Serialize, V: ?Sized + Serialize>(
        &mut self,
        key: &K,
        value: &V,
    ) -> Result<(), Self::Error> {
        let key_str = key.serialize(CanonicalMapKeySerializer)?;
        self.insert_entry(key_str, value)
    }

    fn end(self) -> Result<(), Self::Error> {
        self.finish()
    }
}

impl SerializeStruct for CanonicalMapSerializer<'_> {
    type Ok = ();
    type Error = CanonicalSerError;

    fn serialize_field<T: ?Sized + Serialize>(
        &mut self,
        key: &'static str,
        value: &T,
    ) -> Result<(), Self::Error> {
        self.insert_entry(key.to_owned(), value)
    }

    fn end(self) -> Result<(), Self::Error> {
        self.finish()
    }
}

impl SerializeStructVariant for CanonicalMapSerializer<'_> {
    type Ok = ();
    type Error = CanonicalSerError;

    fn serialize_field<T: ?Sized + Serialize>(
        &mut self,
        key: &'static str,
        value: &T,
    ) -> Result<(), Self::Error> {
        self.insert_entry(key.to_owned(), value)
    }

    fn end(self) -> Result<(), Self::Error> {
        self.finish()
    }
}
