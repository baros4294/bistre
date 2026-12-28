//! Direct canonical JSON serializer that writes sorted-key compact JSON bytes
//! without allocating an intermediate `serde_json::Value` DOM tree.

use std::collections::BTreeMap;
use std::fmt;

use serde::ser::{
    self, Impossible, Serialize, SerializeMap, SerializeSeq, SerializeStruct,
    SerializeStructVariant, SerializeTuple, SerializeTupleStruct, SerializeTupleVariant,
    Serializer,
};

#[derive(Debug)]
pub(super) struct CanonicalSerError(String);

impl fmt::Display for CanonicalSerError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for CanonicalSerError {}

impl ser::Error for CanonicalSerError {
    fn custom<T: fmt::Display>(msg: T) -> Self {
        Self(msg.to_string())
    }
}

fn write_json_primitive<T: Serialize + ?Sized>(
    out: &mut Vec<u8>,
    value: &T,
) -> Result<(), CanonicalSerError> {
    serde_json::to_writer(out, value).map_err(|err| CanonicalSerError(err.to_string()))
}

pub(super) fn write_canonical_json_value<T: Serialize + ?Sized>(
    value: &T,
    out: &mut Vec<u8>,
) -> Result<(), CanonicalSerError> {
    value.serialize(CanonicalJsonSerializer { out })
}

#[cfg(test)]
pub(super) fn to_canonical_json_bytes<T: Serialize + ?Sized>(
    value: &T,
) -> Result<Vec<u8>, CanonicalSerError> {
    let mut out = Vec::with_capacity(128);
    write_canonical_json_value(value, &mut out)?;
    Ok(out)
}

struct CanonicalJsonSerializer<'a> {
    out: &'a mut Vec<u8>,
}

impl<'a> Serializer for CanonicalJsonSerializer<'a> {
    type Ok = ();
    type Error = CanonicalSerError;

    type SerializeSeq = CanonicalSeqSerializer<'a>;
    type SerializeTuple = CanonicalSeqSerializer<'a>;
    type SerializeTupleStruct = CanonicalSeqSerializer<'a>;
    type SerializeTupleVariant = CanonicalSeqSerializer<'a>;
    type SerializeMap = CanonicalMapSerializer<'a>;
    type SerializeStruct = CanonicalMapSerializer<'a>;
    type SerializeStructVariant = CanonicalMapSerializer<'a>;

    fn serialize_bool(self, v: bool) -> Result<(), Self::Error> {
        self.out
            .extend_from_slice(if v { b"true" } else { b"false" });
        Ok(())
    }

    fn serialize_i8(self, v: i8) -> Result<(), Self::Error> {
        write_json_primitive(self.out, &v)
    }

    fn serialize_i16(self, v: i16) -> Result<(), Self::Error> {
        write_json_primitive(self.out, &v)
    }

    fn serialize_i32(self, v: i32) -> Result<(), Self::Error> {
        write_json_primitive(self.out, &v)
    }

    fn serialize_i64(self, v: i64) -> Result<(), Self::Error> {
        write_json_primitive(self.out, &v)
    }

    fn serialize_i128(self, v: i128) -> Result<(), Self::Error> {
        write_json_primitive(self.out, &v)
    }

    fn serialize_u8(self, v: u8) -> Result<(), Self::Error> {
        write_json_primitive(self.out, &v)
    }

    fn serialize_u16(self, v: u16) -> Result<(), Self::Error> {
        write_json_primitive(self.out, &v)
    }

    fn serialize_u32(self, v: u32) -> Result<(), Self::Error> {
        write_json_primitive(self.out, &v)
    }

    fn serialize_u64(self, v: u64) -> Result<(), Self::Error> {
        write_json_primitive(self.out, &v)
    }

    fn serialize_u128(self, v: u128) -> Result<(), Self::Error> {
        write_json_primitive(self.out, &v)
    }

    fn serialize_f32(self, v: f32) -> Result<(), Self::Error> {
        write_json_primitive(self.out, &v)
    }

    fn serialize_f64(self, v: f64) -> Result<(), Self::Error> {
        write_json_primitive(self.out, &v)
    }

    fn serialize_char(self, v: char) -> Result<(), Self::Error> {
        let mut buf = [0_u8; 4];
        write_json_primitive(self.out, v.encode_utf8(&mut buf))
    }

    fn serialize_str(self, v: &str) -> Result<(), Self::Error> {
        write_json_primitive(self.out, v)
    }

    fn serialize_bytes(self, v: &[u8]) -> Result<(), Self::Error> {
        self.out.push(b'[');
        for (idx, byte) in v.iter().enumerate() {
            if idx > 0 {
                self.out.push(b',');
            }
            write_json_primitive(self.out, byte)?;
        }
        self.out.push(b']');
        Ok(())
    }

    fn serialize_none(self) -> Result<(), Self::Error> {
        self.out.extend_from_slice(b"null");
        Ok(())
    }

    fn serialize_some<T: ?Sized + Serialize>(self, value: &T) -> Result<(), Self::Error> {
        value.serialize(self)
    }

    fn serialize_unit(self) -> Result<(), Self::Error> {
        self.out.extend_from_slice(b"null");
        Ok(())
    }

    fn serialize_unit_struct(self, _name: &'static str) -> Result<(), Self::Error> {
        self.out.extend_from_slice(b"null");
        Ok(())
    }

    fn serialize_unit_variant(
        self,
        _name: &'static str,
        _variant_index: u32,
        variant: &'static str,
    ) -> Result<(), Self::Error> {
        write_json_primitive(self.out, variant)
    }

    fn serialize_newtype_struct<T: ?Sized + Serialize>(
        self,
        _name: &'static str,
        value: &T,
    ) -> Result<(), Self::Error> {
        value.serialize(self)
    }

    fn serialize_newtype_variant<T: ?Sized + Serialize>(
        self,
        _name: &'static str,
        _variant_index: u32,
        variant: &'static str,
        value: &T,
    ) -> Result<(), Self::Error> {
        self.out.push(b'{');
        write_json_primitive(self.out, variant)?;
        self.out.push(b':');
        write_canonical_json_value(value, self.out)?;
        self.out.push(b'}');
        Ok(())
    }

    fn serialize_seq(self, _len: Option<usize>) -> Result<Self::SerializeSeq, Self::Error> {
        self.out.push(b'[');
        Ok(CanonicalSeqSerializer {
            out: self.out,
            first: true,
            closing: b"]",
        })
    }

    fn serialize_tuple(self, _len: usize) -> Result<Self::SerializeTuple, Self::Error> {
        self.out.push(b'[');
        Ok(CanonicalSeqSerializer {
            out: self.out,
            first: true,
            closing: b"]",
        })
    }

    fn serialize_tuple_struct(
        self,
        _name: &'static str,
        _len: usize,
    ) -> Result<Self::SerializeTupleStruct, Self::Error> {
        self.out.push(b'[');
        Ok(CanonicalSeqSerializer {
            out: self.out,
            first: true,
            closing: b"]",
        })
    }

    fn serialize_tuple_variant(
        self,
        _name: &'static str,
        _variant_index: u32,
        variant: &'static str,
        _len: usize,
    ) -> Result<Self::SerializeTupleVariant, Self::Error> {
        self.out.push(b'{');
        write_json_primitive(self.out, variant)?;
        self.out.extend_from_slice(b":[");
        Ok(CanonicalSeqSerializer {
            out: self.out,
            first: true,
            closing: b"]}",
        })
    }

    fn serialize_map(self, _len: Option<usize>) -> Result<Self::SerializeMap, Self::Error> {
        Ok(CanonicalMapSerializer::new(self.out, None))
    }

    fn serialize_struct(
        self,
        _name: &'static str,
        _len: usize,
    ) -> Result<Self::SerializeStruct, Self::Error> {
        Ok(CanonicalMapSerializer::new(self.out, None))
    }

    fn serialize_struct_variant(
        self,
        _name: &'static str,
        _variant_index: u32,
        variant: &'static str,
        _len: usize,
    ) -> Result<Self::SerializeStructVariant, Self::Error> {
        Ok(CanonicalMapSerializer::new(self.out, Some(variant)))
    }
}

struct CanonicalSeqSerializer<'a> {
    out: &'a mut Vec<u8>,
    first: bool,
    closing: &'static [u8],
}

impl CanonicalSeqSerializer<'_> {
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

struct CanonicalMapSerializer<'a> {
    out: &'a mut Vec<u8>,
    entries: BTreeMap<String, Vec<u8>>,
    pending_key: Option<String>,
    variant: Option<&'static str>,
}

impl<'a> CanonicalMapSerializer<'a> {
    const fn new(out: &'a mut Vec<u8>, variant: Option<&'static str>) -> Self {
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

struct CanonicalMapKeySerializer;

fn key_err() -> CanonicalSerError {
    CanonicalSerError("map key must be a string or scalar".to_owned())
}

impl Serializer for CanonicalMapKeySerializer {
    type Ok = String;
    type Error = CanonicalSerError;

    type SerializeSeq = Impossible<String, CanonicalSerError>;
    type SerializeTuple = Impossible<String, CanonicalSerError>;
    type SerializeTupleStruct = Impossible<String, CanonicalSerError>;
    type SerializeTupleVariant = Impossible<String, CanonicalSerError>;
    type SerializeMap = Impossible<String, CanonicalSerError>;
    type SerializeStruct = Impossible<String, CanonicalSerError>;
    type SerializeStructVariant = Impossible<String, CanonicalSerError>;

    fn serialize_bool(self, v: bool) -> Result<String, Self::Error> {
        Ok(if v { "true" } else { "false" }.to_owned())
    }

    fn serialize_i8(self, v: i8) -> Result<String, Self::Error> {
        Ok(v.to_string())
    }

    fn serialize_i16(self, v: i16) -> Result<String, Self::Error> {
        Ok(v.to_string())
    }

    fn serialize_i32(self, v: i32) -> Result<String, Self::Error> {
        Ok(v.to_string())
    }

    fn serialize_i64(self, v: i64) -> Result<String, Self::Error> {
        Ok(v.to_string())
    }

    fn serialize_i128(self, v: i128) -> Result<String, Self::Error> {
        Ok(v.to_string())
    }

    fn serialize_u8(self, v: u8) -> Result<String, Self::Error> {
        Ok(v.to_string())
    }

    fn serialize_u16(self, v: u16) -> Result<String, Self::Error> {
        Ok(v.to_string())
    }

    fn serialize_u32(self, v: u32) -> Result<String, Self::Error> {
        Ok(v.to_string())
    }

    fn serialize_u64(self, v: u64) -> Result<String, Self::Error> {
        Ok(v.to_string())
    }

    fn serialize_u128(self, v: u128) -> Result<String, Self::Error> {
        Ok(v.to_string())
    }

    fn serialize_f32(self, _v: f32) -> Result<String, Self::Error> {
        Err(key_err())
    }

    fn serialize_f64(self, _v: f64) -> Result<String, Self::Error> {
        Err(key_err())
    }

    fn serialize_char(self, v: char) -> Result<String, Self::Error> {
        Ok(v.to_string())
    }

    fn serialize_str(self, v: &str) -> Result<String, Self::Error> {
        Ok(v.to_owned())
    }

    fn serialize_bytes(self, _v: &[u8]) -> Result<String, Self::Error> {
        Err(key_err())
    }

    fn serialize_none(self) -> Result<String, Self::Error> {
        Err(key_err())
    }

    fn serialize_some<T: ?Sized + Serialize>(self, _value: &T) -> Result<String, Self::Error> {
        Err(key_err())
    }

    fn serialize_unit(self) -> Result<String, Self::Error> {
        Err(key_err())
    }

    fn serialize_unit_struct(self, _name: &'static str) -> Result<String, Self::Error> {
        Err(key_err())
    }

    fn serialize_unit_variant(
        self,
        _name: &'static str,
        _variant_index: u32,
        variant: &'static str,
    ) -> Result<String, Self::Error> {
        Ok(variant.to_owned())
    }

    fn serialize_newtype_struct<T: ?Sized + Serialize>(
        self,
        _name: &'static str,
        value: &T,
    ) -> Result<String, Self::Error> {
        value.serialize(self)
    }

    fn serialize_newtype_variant<T: ?Sized + Serialize>(
        self,
        _name: &'static str,
        _variant_index: u32,
        _variant: &'static str,
        _value: &T,
    ) -> Result<String, Self::Error> {
        Err(key_err())
    }

    fn serialize_seq(self, _len: Option<usize>) -> Result<Self::SerializeSeq, Self::Error> {
        Err(key_err())
    }

    fn serialize_tuple(self, _len: usize) -> Result<Self::SerializeTuple, Self::Error> {
        Err(key_err())
    }

    fn serialize_tuple_struct(
        self,
        _name: &'static str,
        _len: usize,
    ) -> Result<Self::SerializeTupleStruct, Self::Error> {
        Err(key_err())
    }

    fn serialize_tuple_variant(
        self,
        _name: &'static str,
        _variant_index: u32,
        _variant: &'static str,
        _len: usize,
    ) -> Result<Self::SerializeTupleVariant, Self::Error> {
        Err(key_err())
    }

    fn serialize_map(self, _len: Option<usize>) -> Result<Self::SerializeMap, Self::Error> {
        Err(key_err())
    }

    fn serialize_struct(
        self,
        _name: &'static str,
        _len: usize,
    ) -> Result<Self::SerializeStruct, Self::Error> {
        Err(key_err())
    }

    fn serialize_struct_variant(
        self,
        _name: &'static str,
        _variant_index: u32,
        _variant: &'static str,
        _len: usize,
    ) -> Result<Self::SerializeStructVariant, Self::Error> {
        Err(key_err())
    }
}
