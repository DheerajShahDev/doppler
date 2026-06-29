import json
import os
import sys

class InvariantHypothesisGenerator:
    def __init__(self, context_file: str = "slither_llm_context.json"):
        self.context_file = context_file
        self.raw_context = self._load_context()

    def _load_context(self) -> dict:
        if not os.path.exists(self.context_file):
            print(f"[-] Missing context file: {self.context_file}. Run initialize_analyzer.py first.", file=sys.stderr)
            sys.exit(1)
        with open(self.context_file, "r") as f:
            return json.load(f)

    def identify_high_risk_vectors(self, contract: dict) -> list:
        """
        Heuristic pre-analysis to point the LLM exactly where state collisions,
        unprotected writes, or dangerous logic patterns can break invariants.
        """
        vectors = []
        state_vars = set(contract.get("state_variables", []))
        
        for func in contract.get("functions", []):
            # Vector 1: Public/External state writes lacking common modifier protections
            if func["visibility"] in ["public", "external"] and func["state_variables_written"]:
                has_protection = any(mod.lower() in ["onlyowner", "auth", "onlyrole", "nonreentrant"] for mod in func["modifiers"])
                if not has_protection:
                    vectors.append({
                        "type": "UNPROTECTED_STATE_WRITE",
                        "function": func["name"],
                        "details": f"Writes to {func['state_variables_written']} with no obvious auth modifiers."
                    })

            # Vector 2: Reentrancy opportunities via high-level external contracts
            if func["high_level_calls"] and func["state_variables_written"]:
                vectors.append({
                    "type": "POTENTIAL_REENTRANCY_STATE_MISMATCH",
                    "function": func["name"],
                    "details": f"Performs high-level calls ({func['high_level_calls']}) while mutating state ({func['state_variables_written']})."
                })

        return vectors

    def construct_system_prompt(self) -> str:
        return """You are an advanced adversarial smart contract security engineer and math-invariant specialist.
Your task is to review the provided high-fidelity Slither AST metadata, state dependency maps, and SSA IR listings of a Solidity codebase, and design a set of comprehensive Foundry invariant tests.

CRITICAL RULES FOR INVARIANT GENERATION:
1. Focus entirely on system-level state properties that must NEVER be violated (e.g., Total Supply == sum of balances, system solvent state, locked fees tracking).
2. Do not write generic unit tests or exploit payloads. Write conditional or unconditional properties inside `invariant_` functions.
3. Target reentrancy vectors, mathematical underflows/overflows, accounting desynchronizations, and broken access controls.
4. Output executable, syntactically clean Solidity code utilizing Foundry's test framework (`Test`).
"""

    def compile_prompt_payload(self, output_prompt_file: str = "llm_invariant_prompt.txt"):
        """
        Stitches the structural context, raw SSA information, and high-risk vectors
        into a definitive, optimized execution prompt.
        """
        print("[*] Processing Slither context graph for LLM synthesis...")
        
        final_prompt = []
        final_prompt.append(self.construct_system_prompt())
        final_prompt.append("\n=================== SYSTEM GRAPH CONTEXT ===================\n")
        
        for contract in self.raw_context.get("contracts", []):
            final_prompt.append(f"### Contract: {contract['name']}")
            final_prompt.append(f"Path: {contract['file_path']}")
            final_prompt.append(f"State Variables: {contract['state_variables']}")
            
            # Inject pre-analyzed risk patterns to keep LLM anchored
            risk_vectors = self.identify_high_risk_vectors(contract)
            if risk_vectors:
                final_prompt.append("Identified High-Risk Attack Vectors:")
                for vec in risk_vectors:
                    final_prompt.append(f"  - [{vec['type']}] in function `{vec['function']}`: {vec['details']}")
            
            final_prompt.append("\nFunctions & Internal Data-Flow Graph (SSA IR):")
            for func in contract.get("functions", []):
                # Only include functions that actually modify state or cross-call to optimize context window size
                if not func["state_variables_read"] and not func["state_variables_written"] and not func["high_level_calls"]:
                    continue
                    
                final_prompt.append(f"  - Function: {func['name']} ({func['visibility']})")
                final_prompt.append(f"    Modifiers: {func['modifiers']}")
                final_prompt.append(f"    Reads State: {func['state_variables_read']}")
                final_prompt.append(f"    Writes State: {func['state_variables_written']}")
                final_prompt.append(f"    External Calls: {func['high_level_calls']}")
                
                if func["ssa_irs"]:
                    final_prompt.append("    SSA IR Instructions:")
                    for ir in func["ssa_irs"][:25]:  # Clamp to top 25 instructions per function to keep context ultra-dense
                        final_prompt.append(f"      {ir}")
            final_prompt.append("\n" + "="*50 + "\n")

        final_prompt.append("""
Based on the execution patterns above, generate 5-10 strict Foundry invariant tests targeting these specific contracts. 
Format the response cleanly as a ready-to-run Foundry test contract file using markdown blocks.
""")

        with open(output_prompt_file, "w") as f:
            f.write("\n".join(final_prompt))
            
        print(f"[+] Definitive LLM prompt generated and exported to: {output_prompt_file}")

if __name__ == "__main__":
    generator = InvariantHypothesisGenerator()
    generator.compile_prompt_payload()