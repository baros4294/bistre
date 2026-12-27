//! Google Gemini history serialization: Interactions API turns and classic `generateContent`
//! contents, with verified thought signatures (or the documented bypass) on function calls.

mod generate_content;
mod interactions;

pub(crate) use generate_content::{
    build_gemini_generate_contents_with_opts, gemini_generate_content_tools,
};
pub(crate) use interactions::{
    build_gemini_interactions_input_with_opts, convert_gemini_step_list_to_turn_list,
    convert_gemini_turn_list_to_step_list,
};
