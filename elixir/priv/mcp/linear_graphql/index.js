import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import { z } from "zod";

const server = new McpServer({
  name: "symphony-linear",
  version: "1.0.0",
});

server.tool(
  "linear_graphql",
  "Execute a raw GraphQL query or mutation against Linear using Symphony's configured auth.",
  {
    query: z.string().describe("GraphQL query or mutation string"),
    variables: z.object({}).passthrough().optional().describe("Optional variables for the GraphQL query"),
  },
  async ({ query, variables }) => {
    const apiKey = process.env.LINEAR_API_KEY;
    const endpoint =
      process.env.LINEAR_ENDPOINT || "https://api.linear.app/graphql";

    if (!apiKey) {
      return {
        content: [
          {
            type: "text",
            text: JSON.stringify({ error: "LINEAR_API_KEY is not set" }),
          },
        ],
        isError: true,
      };
    }

    try {
      const response = await fetch(endpoint, {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          Authorization: apiKey,
        },
        body: JSON.stringify({ query, variables }),
      });

      const body = await response.json();

      const hasErrors =
        !response.ok || (body.errors && body.errors.length > 0);

      return {
        content: [
          {
            type: "text",
            text: JSON.stringify(body, null, 2),
          },
        ],
        isError: hasErrors,
      };
    } catch (err) {
      return {
        content: [
          {
            type: "text",
            text: JSON.stringify({ error: err.message }),
          },
        ],
        isError: true,
      };
    }
  }
);

const transport = new StdioServerTransport();
await server.connect(transport);
