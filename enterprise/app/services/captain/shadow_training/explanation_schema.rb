# frozen_string_literal: true

class Captain::ShadowTraining::ExplanationSchema < RubyLLM::Schema
  string :explanation,
         description: 'One concise Russian sentence (under 220 characters) explaining the verdict without any patient PII.'
end
