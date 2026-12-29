//! Google Gemini history serialization: Interactions API turns and classic `generateContent`
//! contents, with verified thought signatures (or the documented bypass) on function calls.

mod generate_content;
mod generate_content_types;
mod interactions;
mod interactions_convert;

pub(crate) use generate_content::{
    GeminiContent, GeminiGcTool, append_gemini_gc_transient_images, build_gemini_generate_contents,
    gemini_generate_content_tools,
};
pub(crate) use interactions::{
    GeminiInteractionStep, GeminiInteractionTurn, append_gemini_interactions_transient_images,
    build_gemini_interactions_input,
};
pub(crate) use interactions_convert::{
    convert_gemini_step_list_to_turn_list, convert_gemini_turn_list_to_step_list, steps_to_turns,
};

#[cfg(test)]
pub(crate) use generate_content::{GeminiPart, build_gemini_generate_contents_with_opts};
#[cfg(test)]
pub(crate) use interactions::{GeminiInteractionPart, build_gemini_interactions_input_with_opts};
