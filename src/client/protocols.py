"""Client capabilities used by the multi-score tools."""

from typing import Protocol


class CommandClient(Protocol):
    """Send an action to the current document."""

    async def send_command(self, action: str, params: dict) -> dict:
        """Return the plugin response for an action."""
        ...


class InstanceDirectory(Protocol):
    """Enumerate connected MuseScore windows."""

    async def list_instances(self) -> dict:
        """Return the broker listing and the current selection."""
        ...


class LaunchClient(InstanceDirectory, Protocol):
    """Prepare the broker before opening a document."""

    async def ensure_broker(self) -> None:
        """Wait for the broker to accept requests."""
        ...


class FileClient(InstanceDirectory, Protocol):
    """Send a file operation to a specific instance."""

    async def send_command(
        self,
        action: str,
        params: dict | None = None,
        *,
        instance_id: str | None = None,
    ) -> dict:
        """Dispatch a file operation with an optional explicit target."""
        ...
