//! Direct canonical JSON serializer that writes sorted-key compact JSON bytes
//! without allocating an intermediate `serde_json::Value` DOM tree.

mod compound;
mod map_key;

use std::fmt;

use serde::ser::{self, Serialize, Serializer};

use compound::{CanonicalMapSerializer, CanonicalSeqSerializer};

#[derive(Debug)]
pub(in super::super) struct CanonicalSerError(pub(super) String);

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

pub(super) fn write_json_primitive<T: Serialize + ?Sized>(
    out: &mut Vec<u8>,
    value: &T,
) -> Result<(), CanonicalSerError> {
    serde_json::to_writer(out, value).map_err(|err| CanonicalSerError(err.to_string()))
}

pub(in super::super) fn write_canonical_json_value<T: Serialize + ?Sized>(
    value: &T,
    out: &mut Vec<u8>,
) -> Result<(), CanonicalSerError> {
    value.serialize(CanonicalJsonSerializer { out })
}

#[cfg(test)]
pub(in super::super) fn to_canonical_json_bytes<T: Serialize + ?Sized>(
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
        Ok(CanonicalSeqSerializer::new(self.out, b"]"))
    }

    fn serialize_tuple(self, _len: usize) -> Result<Self::SerializeTuple, Self::Error> {
        self.out.push(b'[');
        Ok(CanonicalSeqSerializer::new(self.out, b"]"))
    }

    fn serialize_tuple_struct(
        self,
        _name: &'static str,
        _len: usize,
    ) -> Result<Self::SerializeTupleStruct, Self::Error> {
        self.out.push(b'[');
        Ok(CanonicalSeqSerializer::new(self.out, b"]"))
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
        Ok(CanonicalSeqSerializer::new(self.out, b"]}"))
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
