# frozen_string_literal: true

require "spec_helper"
require "json"

class WeatherTool < RubyLLM::Tool
  description "Gets the weather"
  parameter :city, type: "string"

  def execute(city:)
    { temperature: 20 }
  end
end

class SupportAgent < RubyLLM::Agent
  model "gpt-4o"
end

class ResearchAgent < RubyLLM::Agent
  model "gpt-4o"
end

RSpec.describe Sentry::Agents::RubyLLM::Instrumenter do
  before do
    RubyLLM.config.instrumenter = nil
    perform_basic_setup do |config|
      config.traces_sample_rate = 1.0
      config.data_collection.gen_ai.inputs = true
      config.data_collection.gen_ai.outputs = true
    end
  end

  after do
    RubyLLM.config.instrumenter = nil
    RubyLLM.config.openai_api_key = nil
    RubyLLM.config.bedrock_region = nil
    RubyLLM.config.bedrock_api_key = nil
    RubyLLM.config.bedrock_secret_key = nil
  end

  it "installs idempotently during Sentry initialization" do
    instrumenter = RubyLLM.config.instrumenter

    expect(instrumenter).to be_a(described_class)
  end

  it "installs on an isolated RubyLLM context" do
    context = RubyLLM.context
    context.config.instrumenter = nil

    Sentry::Agents::RubyLLM.install(context.config)

    expect(context.config.instrumenter).to be_a(described_class)
  end

  it "creates a standalone chat transaction and serializes content" do
    result = ask_chat(
      chat: new_chat(instructions: "Be concise", temperature: 0.2, max_output_tokens: 20)
    )

    expect(result.content).to eq("Paris")

    event = transaction_event
    data = event.contexts[:trace][:data]
    expect(event.transaction).to eq("chat gpt-4o")
    expect(event.contexts[:trace][:op]).to eq("gen_ai.chat")
    expect(data["gen_ai.operation.name"]).to eq("chat")
    expect(data["gen_ai.provider.name"]).to eq("openai")
    expect(data["gen_ai.request.model"]).to eq("gpt-4o")
    expect(data["gen_ai.request.temperature"]).to eq(0.2)
    expect(data["gen_ai.request.max_tokens"]).to eq(20)
    expect(JSON.parse(data["gen_ai.input.messages"])).to eq(
      [{ "role" => "user", "parts" => [{ "type" => "text", "content" => "What is the capital of France?" }] }]
    )
    expect(JSON.parse(data["gen_ai.system_instructions"])).to eq(
      [{ "type" => "text", "content" => "Be concise" }]
    )
    expect(JSON.parse(data["gen_ai.output.messages"])).to eq(
      [{ "role" => "assistant", "parts" => [{ "type" => "text", "content" => "Paris" }] }]
    )
    expect(data["gen_ai.response.model"]).to eq("gpt-4o")
    expect(data["gen_ai.response.finish_reasons"]).to eq(["stop"])
  end

  it "links AI spans to the current conversation" do
    Sentry.set_conversation_id("conv_123")
    ask_chat(response: tool_responses, chat: new_chat(tools: [WeatherTool]))

    event = transaction_event
    expect(event.contexts[:trace][:data]["gen_ai.conversation.id"]).to eq("conv_123")
    expect(event.spans.map { |span| span[:data]["gen_ai.conversation.id"] }).to all(eq("conv_123"))
  end

  it "links agent spans with RubyLLM's stable chat ID" do
    RubyLLM.config.openai_api_key = "test"
    chat = SupportAgent.chat
    allow(chat.instance_variable_get(:@run)).to receive(:chat_id).and_return(123)
    ask_chat(chat: chat)

    event = transaction_event
    expect(event.contexts[:trace][:data]["gen_ai.conversation.id"]).to eq("123")
    expect(Sentry.get_current_scope.conversation_id).to be_nil
  end

  it "serializes function and provider tool definitions" do
    ask_chat(
      chat: new_chat(
        tools: [WeatherTool],
        provider_tools: [
          :web_search,
          { type: "function", function: { name: "lookup", parameters: { type: "object" } } }
        ]
      )
    )

    event = transaction_event
    definitions = JSON.parse(event.contexts[:trace][:data]["gen_ai.tool.definitions"])
    expect(definitions).to eq(
      [
        {
          "type" => "function",
          "name" => "weather",
          "description" => "Gets the weather",
          "parameters" => {
            "type" => "object",
            "properties" => { "city" => { "type" => "string" } },
            "required" => ["city"],
            "additionalProperties" => false,
            "strict" => true
          }
        },
        { "type" => "web_search", "name" => "web_search" },
        { "type" => "function", "name" => "lookup", "parameters" => { "type" => "object" } }
      ]
    )
  end

  context "when tracing is disabled" do
    before do
      Sentry.configuration.traces_sample_rate = nil
    end

    it "passes the chat through to RubyLLM without creating a transaction" do
      expect(ask_chat.content).to eq("Paris")
      expect(transaction_event).to be_nil
    end
  end

  context "when another instrumenter is configured" do
    before do
      Sentry.configuration.instrumenter = :otel
    end

    it "passes the chat through to RubyLLM without creating a transaction" do
      expect(ask_chat.content).to eq("Paris")
      expect(transaction_event).to be_nil
    end
  end

  it "records semantic provider, streaming, and reasoning attributes" do
    chat = new_chat(provider: "bedrock", thinking: { effort: :high })
    ask_chat(chat: chat) { |_chunk| }

    event = transaction_event
    data = event.contexts[:trace][:data]
    expect(data["gen_ai.provider.name"]).to eq("aws.bedrock")
    expect(data["gen_ai.response.streaming"]).to be(true)
    expect(data["gen_ai.request.reasoning.level"]).to eq("high")
  end

  it "keeps model spans as children of an existing transaction and restores scope" do
    parent = Sentry.start_transaction(name: "parent", op: "test")
    Sentry.get_current_scope.set_span(parent)

    ask_chat(response: tool_responses, chat: new_chat(tools: [WeatherTool]))

    expect(Sentry.get_current_scope.get_span).to eq(parent)
    parent.finish

    event = transaction_event
    expect(event.transaction).to eq("parent")
    expect(event.spans.count { |span| span[:op] == "gen_ai.chat" }).to eq(2)
    expect(event.spans.count { |span| span[:op] == "gen_ai.execute_tool" }).to eq(1)
    expect(event.spans.map { |span| span[:parent_span_id] }).to all(eq(parent.span_id))
  end

  %i[threads fibers].each do |concurrency|
    it "propagates the parent span through concurrent #{concurrency} tool execution" do
      parent = Sentry.start_transaction(name: "parent", op: "test")
      Sentry.get_current_scope.set_span(parent)

      ask_chat(
        response: concurrent_tool_responses,
        chat: new_chat(tools: [WeatherTool], concurrency: concurrency)
      )

      expect(Sentry.get_current_scope.get_span).to eq(parent)

      parent.finish
      event = transaction_event
      tool_spans = event.spans.select { |span| span[:op] == "gen_ai.execute_tool" }
      expect(tool_spans.size).to eq(2)
      expect(tool_spans.map { |span| span[:parent_span_id] }).to all(eq(parent.span_id))
    end
  end

  it "records usage from RubyLLM responses" do
    response = message(
      role: :assistant,
      content: "done",
      tokens: RubyLLM::Tokens.new(input: 10, output: 6, cache_read: 2, cache_write: 3, thinking: 1)
    )

    ask_chat(response: response)

    event = transaction_event
    data = event.contexts[:trace][:data]
    expect(data["gen_ai.usage.input_tokens"]).to eq(15)
    expect(data["gen_ai.usage.output_tokens"]).to eq(6)
    expect(data["gen_ai.usage.cache_read.input_tokens"]).to eq(2)
    expect(data["gen_ai.usage.cache_creation.input_tokens"]).to eq(3)
    expect(data["gen_ai.usage.reasoning.output_tokens"]).to eq(1)
  end

  it "creates a tool transaction with gated arguments and results" do
    ask_chat(response: tool_responses, chat: new_chat(tools: [WeatherTool]))

    Sentry.get_current_client.flush
    event = sentry_events.find { |item| item.is_a?(Sentry::TransactionEvent) && item.transaction == "execute_tool weather" }
    data = event.contexts[:trace][:data]
    expect(event.transaction).to eq("execute_tool weather")
    expect(event.contexts[:trace][:op]).to eq("gen_ai.execute_tool")
    expect(data["gen_ai.operation.name"]).to eq("execute_tool")
    expect(data["gen_ai.tool.name"]).to eq("weather")
    expect(data["gen_ai.tool.call.id"]).to match(/\A[0-9a-f-]{36}\z/)
    expect(data["gen_ai.tool.type"]).to eq("function")
    expect(data["gen_ai.tool.description"]).to eq("Gets the weather")
    expect(JSON.parse(data["gen_ai.tool.call.arguments"])).to eq("city" => "Paris")
    expect(JSON.parse(data["gen_ai.tool.call.result"])).to eq("temperature" => 20)
  end

  it "gates tool arguments and results independently" do
    Sentry.configuration.data_collection.gen_ai.inputs = false
    Sentry.configuration.data_collection.gen_ai.outputs = false

    ask_chat(response: tool_responses, chat: new_chat(tools: [WeatherTool]))

    Sentry.get_current_client.flush
    event = sentry_events.find { |item| item.is_a?(Sentry::TransactionEvent) && item.transaction == "execute_tool weather" }
    data = event.contexts[:trace][:data]
    expect(data["gen_ai.tool.name"]).to eq("weather")
    expect(data).not_to have_key("gen_ai.tool.call.arguments")
    expect(data).not_to have_key("gen_ai.tool.call.result")
  end

  it "gates input and output content independently" do
    Sentry.configuration.data_collection.gen_ai.inputs = false
    Sentry.configuration.data_collection.gen_ai.outputs = false
    response = message(role: :assistant, content: "secret")

    ask_chat(response: response, chat: new_chat)

    event = transaction_event
    data = event.contexts[:trace][:data]
    expect(data).not_to have_key("gen_ai.input.messages")
    expect(data).not_to have_key("gen_ai.system_instructions")
    expect(data).not_to have_key("gen_ai.output.messages")
    expect(data["gen_ai.request.model"]).to eq("gpt-4o")
  end

  it "passes through application exceptions" do
    allow_any_instance_of(RubyLLM::Provider).to receive(:complete).and_raise("boom")

    expect { new_chat.ask("hello") }.to raise_error(RuntimeError, "boom")
  end

  describe "agents" do
    before do
      RubyLLM.config.openai_api_key = "test"
    end

    it "keeps inferred conversation IDs local to each agent run" do
      key = "gen_ai.conversation.id"
      [101, 202].each do |chat_id|
        chat = SupportAgent.chat.with_tools(WeatherTool)
        allow(chat.instance_variable_get(:@run)).to receive(:chat_id).and_return(chat_id)
        ask_chat(response: tool_responses, chat: chat)
      end

      Sentry.get_current_client.flush
      events = sentry_events.grep(Sentry::TransactionEvent)
      expect(events.map { |event| event.contexts[:trace][:data][key] }).to eq(["101", "202"])
      events.each do |event|
        expect(event.spans.map { |span| span[:op] }).to contain_exactly("gen_ai.chat", "gen_ai.chat", "gen_ai.execute_tool")
        expect(event.spans.map { |span| span[:data][key] }).to all(eq(event.contexts[:trace][:data][key]))
      end
      expect(Sentry.get_current_scope.conversation_id).to be_nil
    end

    it "clears the inferred conversation ID when an agent raises" do
      expect do
        RubyLLM.config.instrumenter.instrument("agent.ruby_llm", { chat_id: 101 }) { raise "boom" }
      end.to raise_error(RuntimeError, "boom")

      expect(Sentry.get_current_scope.conversation_id).to be_nil
    end

    it "preserves an explicit conversation ID over RubyLLM's chat ID" do
      Sentry.set_conversation_id("conv_123")
      chat = SupportAgent.chat
      allow(chat.instance_variable_get(:@run)).to receive(:chat_id).and_return(101)

      ask_chat(chat: chat)

      expect(transaction_event.contexts[:trace][:data]["gen_ai.conversation.id"]).to eq("conv_123")
      expect(Sentry.get_current_scope.conversation_id).to eq("conv_123")
    end

    it "creates an invoke_agent span with chat and tool descendants" do
      Sentry.set_conversation_id("conv_123")
      chat = SupportAgent.chat.with_tools(WeatherTool)

      ask_chat(response: tool_responses, chat: chat)

      event = transaction_event
      root_trace = event.contexts[:trace]
      expect(event.transaction).to eq("invoke_agent SupportAgent")
      expect(root_trace[:op]).to eq("gen_ai.invoke_agent")
      expect(root_trace[:data]["gen_ai.operation.name"]).to eq("invoke_agent")
      expect(root_trace[:data]["gen_ai.agent.name"]).to eq("SupportAgent")
      expect(root_trace[:data]["gen_ai.conversation.id"]).to eq("conv_123")
      expect(event.spans.map { |span| span[:op] }).to contain_exactly(
        "gen_ai.chat",
        "gen_ai.chat",
        "gen_ai.execute_tool"
      )
      expect(event.spans.map { |span| span[:data]["gen_ai.agent.name"] }).to all(eq("SupportAgent"))
    end

    it "parents a nested agent under its tool inside an existing transaction" do
      parent = Sentry.start_transaction(name: "parent", op: "test")
      Sentry.get_current_scope.set_span(parent)

      responses = tool_responses(
        name: "research_agent",
        arguments: { task: "Find the capital of France" }
      )

      # ResearchAgent consumes the reply in tool_responses, so SupportAgent needs its own.
      responses << default_response
      ask_chat(response: responses, chat: SupportAgent.chat.with_tools(ResearchAgent))

      expect(Sentry.get_current_scope.get_span).to eq(parent)
      parent.finish

      spans = transaction_event.spans
      expect(spans.size).to eq(6)
      expect(spans.first[:data]["gen_ai.operation.name"]).to eq("invoke_agent")
      expect(span_tree(spans, parent.span_id)).to eq(<<~TREE)
        invoke_agent SupportAgent
          chat gpt-4o
          execute_tool research_agent
            invoke_agent ResearchAgent
              chat gpt-4o
          chat gpt-4o
      TREE
    end

    it "propagates the request's conversation ID to concurrent tool threads" do
      Thread.new do
        Sentry.set_conversation_id("conv_123")
        chat = SupportAgent.chat.with_tools(WeatherTool).with_tool_options(concurrency: :threads)
        ask_chat(response: concurrent_tool_responses, chat: chat)
      end.value

      tool_spans = transaction_event.spans.select { |span| span[:op] == "gen_ai.execute_tool" }
      expect(tool_spans.map { |span| span[:data]["gen_ai.conversation.id"] }).to eq(["conv_123", "conv_123"])
    end

    it "creates an invoke_agent span for every chat turn" do
      chat = SupportAgent.chat
      ask_chat(chat: chat)
      ask_chat(chat: chat)

      Sentry.get_current_client.flush
      events = sentry_events.select { |item| item.is_a?(Sentry::TransactionEvent) }
      expect(events.size).to eq(2)
      expect(events.map { |event| event.contexts[:trace][:op] }).to all(eq("gen_ai.invoke_agent"))
    end
  end

  describe "workflows" do
    it "propagates the pipeline name to chat, tool, and agent spans" do
      result = RubyLLM.workflow("Research") do |workflow|
        workflow.step("Draft") do
          ask_chat(response: tool_responses, chat: new_chat(tools: [WeatherTool])).content
        end
        workflow.step("Review") { ask_chat(chat: SupportAgent.chat).content }
      end

      expect(result).to eq("Paris")
      Sentry.get_current_client.flush
      events = sentry_events.select { |item| item.is_a?(Sentry::TransactionEvent) }

      expect(events.map { |event| event.contexts[:trace][:op] }).to include(
        "gen_ai.chat",
        "gen_ai.execute_tool",
        "gen_ai.invoke_agent"
      )

      events.each do |event|
        expect(event.contexts[:trace][:data]["gen_ai.pipeline.name"]).to eq("Research")
      end
    end
  end

  def span_tree(spans, parent_id, indent = "")
    spans.filter_map do |span|
      next unless span[:parent_span_id] == parent_id

      "#{indent}#{span[:description]}\n" + span_tree(spans, span[:span_id], indent + "  ")
    end.join
  end

  def transaction_event
    Sentry.get_current_client.flush
    sentry_events.find { |event| event.is_a?(Sentry::TransactionEvent) }
  end

  def ask_chat(response: default_response, chat: new_chat, &block)
    responses = response.is_a?(Array) ? response.dup : [response]
    allow_any_instance_of(RubyLLM::Provider).to receive(:complete) { responses.shift }
    chat.ask("What is the capital of France?", &block)
  end

  def new_chat(provider: "openai", instructions: nil, temperature: nil, max_output_tokens: nil, thinking: nil,
               tools: [], provider_tools: [], concurrency: nil)
    if provider == "bedrock"
      RubyLLM.config.bedrock_region = "us-east-1"
      RubyLLM.config.bedrock_api_key = "test"
      RubyLLM.config.bedrock_secret_key = "test"
    else
      RubyLLM.config.openai_api_key = "test"
    end

    chat = RubyLLM.chat(model: "gpt-4o", provider: provider, assume_model_exists: true)
    chat = chat.with_instructions(instructions) if instructions
    chat = chat.with_temperature(temperature) if temperature
    chat = chat.with_max_output_tokens(max_output_tokens) if max_output_tokens
    chat = chat.with_thinking(**thinking) if thinking
    chat = chat.with_tools(*tools) if tools.any?
    chat = chat.with_provider_tools(*provider_tools) if provider_tools.any?
    chat = chat.with_tool_options(concurrency: concurrency) if concurrency
    chat
  end

  def concurrent_tool_responses
    [
      message(
        role: :assistant,
        content: nil,
        model: "gpt-4o",
        finish_reason: :tool_call,
        tool_calls: {
          "call-1" => { name: "weather", arguments: { city: "Paris" } },
          "call-2" => { name: "weather", arguments: { city: "London" } }
        }
      ),
      default_response
    ]
  end

  def default_response
    message(role: :assistant, content: "Paris", model: "gpt-4o", finish_reason: :stop)
  end

  def tool_responses(name: "weather", arguments: { city: "Paris" })
    [
      message(
        role: :assistant,
        content: nil,
        model: "gpt-4o",
        finish_reason: :tool_call,
        tool_calls: { "call-1" => { name: name, arguments: arguments } }
      ),
      default_response
    ]
  end

  def message(**attributes)
    RubyLLM::Message.new({ role: :user, content: "message" }.merge(attributes))
  end
end
