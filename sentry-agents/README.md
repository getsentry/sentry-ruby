# sentry-agents, RubyLLM tracing for Sentry's Ruby client

[![Build Status](https://github.com/getsentry/sentry-ruby/actions/workflows/tests.yml/badge.svg)](https://github.com/getsentry/sentry-ruby/actions/workflows/tests.yml)

`sentry-agents` integrates [RubyLLM](https://github.com/crmne/ruby_llm) with Sentry. Loading the gem instruments the global RubyLLM configuration when Sentry is initialized.

For an isolated RubyLLM context, install the adapter explicitly:

```ruby
context = RubyLLM.context
Sentry::Agents::RubyLLM.install(context.config)
```

## Requirements

- Ruby >= 3.2
- RubyLLM >= 2.2

## Installation

Add the gem to your bundle:

```ruby
gem "sentry-agents"
```

## Agent runs

`RubyLLM::Agent` turns create `gen_ai.invoke_agent` spans. Nested agent runs are preserved, and each new turn on a chat creates its own span.

## Workflows

`RubyLLM.workflow` and its steps propagate `gen_ai.pipeline.name` to chat and tool spans without creating additional spans.

## Conversations

Set the same conversation ID for each request in a chat session to group its AI spans in Sentry:

```ruby
Sentry.set_conversation_id("conv_abc123")
```

The ID is applied to GenAI spans only. Pass `nil` to unset it. Persisted RubyLLM agent chats use their stable chat ID automatically; plain chats require an explicit ID.

## GenAI data collection

Configure prompt and completion content independently:

```ruby
Sentry.init do |config|
  config.data_collection.gen_ai.inputs = true
  config.data_collection.gen_ai.outputs = false
end
```

These settings only control GenAI content. HTTP body, breadcrumb, and exception-local collection have separate controls; disabling GenAI content is not a blanket redaction switch. With RubyLLM 2.2+, also set `RubyLLM.config.redact_error_messages = true` when inputs are disabled so provider errors do not include prompts.
