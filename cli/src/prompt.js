import { createInterface } from 'node:readline';

// Prompt without echoing input (for API keys).
// Non-interactive (piped/CI): resolves to '' immediately — use --key flags instead.
export function promptSecret(question) {
  if (!process.stdin.isTTY) return Promise.resolve('');
  return new Promise((resolve) => {
    const rl = createInterface({ input: process.stdin, output: process.stdout, terminal: true });
    const originalWrite = rl._writeToOutput;
    rl._writeToOutput = function (chunk) {
      if (chunk.includes(question)) originalWrite.call(rl, chunk);
      else originalWrite.call(rl, '*');
    };
    rl.question(question, (answer) => {
      rl.close();
      process.stdout.write('\n');
      resolve(answer.trim());
    });
  });
}

// Prompt with normal echoed input (for non-secret config like GCP project IDs or paths).
// Non-interactive (piped/CI): resolves to '' immediately — use CLI flags instead.
export function promptText(question) {
  if (!process.stdin.isTTY) return Promise.resolve('');
  return new Promise((resolve) => {
    const rl = createInterface({ input: process.stdin, output: process.stdout, terminal: true });
    rl.question(question, (answer) => {
      rl.close();
      resolve(answer.trim());
    });
  });
}
