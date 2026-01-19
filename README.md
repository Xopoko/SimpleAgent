# SimpleAgent

A bash-based autonomous CLI agent that calls a model provider API to execute tasks (OpenAI by default).

## Setup

1. Create or edit `.env` and add your provider API key (OpenAI defaults are supported):
   ```bash
   PROVIDER_API_KEY=your_actual_api_key_here
   ```

2. Make sure the script is executable:
   ```bash
   chmod +x agent.sh
   ```

## Usage

Run the agent with a task description:

```bash
./agent.sh "your task description here"
```

By default, logs show only the model "say" messages. For full verbose logs:

```bash
./agent.sh -v "your task description here"
```

You can also pipe tasks:

```bash
echo "create a hello world script" | ./agent.sh
```

## Configuration

All configuration is done via environment variables in the `.env` file.

Key variables:
- `PROVIDER_API_KEY` (required): Your provider API key (falls back to `OPENAI_API_KEY`)
- `PROVIDER_MODEL` (optional): Model to use (defaults to `gpt-5.2`; falls back to `OPENAI_MODEL`)
- `PROVIDER_BASE_URL` (optional): API base URL (defaults to `https://api.openai.com/v1`; falls back to `OPENAI_BASE_URL`)
- `AGENT_API_TIMEOUT` (optional): API request timeout in seconds (default: 240)
- `AGENT_API_RETRIES` (optional): API retry count (default: 5)
- `AGENT_MAX_STEPS` (optional): Maximum iteration steps (default: 999)
- `AGENT_CMD_TIMEOUT` (optional): Command timeout in seconds (default: 600)

OpenRouter example:
```bash
PROVIDER_API_KEY=your_key
PROVIDER_BASE_URL=https://openrouter.ai/api/v1
PROVIDER_MODEL=openai/gpt-4.1-mini
```

## Requirements

- bash
- curl
- python3
- Provider API access (OpenAI by default)
