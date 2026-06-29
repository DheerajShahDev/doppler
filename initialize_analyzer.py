import os
import sys
import json
from pathlib import Path
from slither import Slither
from slither.core.declarations.contract import Contract

class HighFidelitySlitherEngine:
    def __init__(self, project_root: str):
        self.project_root = os.path.abspath(project_root)
        self.slither_instance = None
        self.analysis_payload = {}

    def initialize_workspace(self):
        """
        Compiles the workspace. Slither automatically detects Foundry/Hardhat 
        and resolves remappings natively.
        """
        print(f"[*] Compiling workspace context at: {self.project_root}")
        
        try:
            self.slither_instance = Slither(
                self.project_root,
                triage_mode=False 
            )
            print("[+] Target workspace compiled successfully into SlithIR context.")
        except Exception as e:
            print(f"[-] Compilation failed during Slither initialization: {str(e)}", file=sys.stderr)
            sys.exit(1)

    def get_clean_target_contracts(self) -> list[Contract]:
        """Filters out test, mock, and dependency files."""
        if not self.slither_instance:
            raise ValueError("Engine must be initialized before filtering target files.")

        core_targets = []
        for contract in self.slither_instance.contracts:
            source_path = contract.source_mapping.filename.absolute
            
            is_lib = "lib/" in source_path or "forge-std" in source_path
            is_test = "test/" in source_path or ".t.sol" in source_path
            is_mock = "mocks/" in source_path
            
            if not (is_lib or is_test or is_mock):
                core_targets.append(contract)
                
        return core_targets

    def generate_llm_payload(self, contracts: list[Contract]):
        """
        Extracts a highly structured JSON dictionary of the contracts, functions, 
        state changes, and SSA IRs to feed directly to your LLM generator.
        """
        payload = {
            "project_root": self.project_root,
            "contracts": []
        }

        for contract in contracts:
            contract_data = {
                "name": contract.name,
                "file_path": contract.source_mapping.filename.short,
                "is_interface": contract.is_interface,
                "is_library": contract.is_library,
                "state_variables": [v.name for v in contract.state_variables],
                "functions": []
            }

            for func in contract.functions:
                if func.is_shadowed:
                    continue
                
                # Safely parse high level calls mapping across multiple Slither API formats
                high_level_calls_list = []
                for call in func.high_level_calls:
                    if isinstance(call, tuple) and len(call) == 2:
                        destination, call_target = call
                        dest_name = destination.name if hasattr(destination, "name") else str(destination)
                        
                        # Resolve the inner target name safely if it is an IR Operation or a Function
                        if hasattr(call_target, "function") and call_target.function:
                            target_name = call_target.function.name
                        elif hasattr(call_target, "name"):
                            target_name = call_target.name
                        else:
                            target_name = "fallback_call"
                            
                        high_level_calls_list.append(f"{dest_name}.{target_name}")

                func_data = {
                    "name": func.canonical_name,
                    "visibility": func.visibility,
                    "modifiers": [m.name for m in func.modifiers],
                    "state_variables_read": [v.name for v in func.state_variables_read],
                    "state_variables_written": [v.name for v in func.state_variables_written],
                    "high_level_calls": high_level_calls_list,
                    "ssa_irs": []
                }

                # Extract SSA (Static Single Assignment) IRs for perfect data-flow tracking
                for node in func.nodes:
                    if node.irs_ssa:
                        for ir in node.irs_ssa:
                            func_data["ssa_irs"].append(str(ir))

                contract_data["functions"].append(func_data)
            
            payload["contracts"].append(contract_data)

        self.analysis_payload = payload
        return payload

    def export_to_json(self, output_file="slither_llm_context.json"):
        """Dumps the extracted graph to a clean JSON file."""
        with open(output_file, "w") as f:
            json.dump(self.analysis_payload, f, indent=4)
        print(f"\n[+] High-fidelity context successfully exported to: {output_file}")


# --- Execution Entry Point ---
if __name__ == "__main__":
    engine = HighFidelitySlitherEngine(project_root=".")
    engine.initialize_workspace()
    
    clean_contracts = engine.get_clean_target_contracts()
    print(f"\n[+] Total contracts discovered in AST: {len(engine.slither_instance.contracts)}")
    print(f"[+] Total core implementation contracts targeted for analysis: {len(clean_contracts)}")
    
    # Generate the structured payload safely
    payload = engine.generate_llm_payload(clean_contracts)
    
    # Export it for the next step in the pipeline
    engine.export_to_json("slither_llm_context.json")