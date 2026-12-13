from src.tools.voices_revision import _selected


from typing import Annotated


def setup_relocation_tools(mcp, client):
    @mcp.tool(description='Relocate explicitly listed complete note attacks between existing staves, preserving pitch, spelling, velocities, onset/end and unrelated spanners. Destination must be a matching chord/rest. Uses whole-score fingerprint and one native undo; does not save.')
    async def apply_attack_relocation_plan(
        plan: Annotated[dict, "Expected score identity and explicit attack relocation list"]
    ):
        if set(plan) != {'expected', 'moves'}:
            raise ValueError('Required fields: expected, moves')
        if not isinstance(plan['moves'], list) or not 1 <= len(plan['moves']) <= 32:
            raise ValueError('Use 1 to 32 moves')
        for move in plan['moves']:
            if set(move) != {'fromStaff','toStaff','voice','startTick','endTick','pitch'}:
                raise ValueError('Invalid move fields')
            if any(type(value) is not int for value in move.values()):
                raise ValueError('Move values must be integers')
        _selected(client, plan['expected'])
        return await client.send_command('apply_attack_relocation_plan', plan)
