# Host and Co-Host services and tasks — discussion

December 16, 2026. This note records a proposed service model. It does not claim that service discovery, Host/Co-Host roles, remote execution or these services are implemented, and does not select a message command protocol.

The user suggests that a Host or Co-Host could perform services such as retrieving or querying Internet information, saving data to a store on the hosting device, and exchanging data between nodes or devices. A participating node with access to a Host or Co-Host could discover the services it offers and request that it perform a Service Task.

## Roles, services and tasks

- **Role:** Host or Co-Host identifies the node's responsibilities and what it may be authorized to operate within a defined scope.
- **Service:** A capability offered by a node, such as Remote Retrieve, local object storage or a requested exchange of outstanding objects.
- **Task:** A particular request to use a service, such as retrieving a specific Ripple validator's status.

A Host or Co-Host does not necessarily offer every service. One node might have Internet access and offer Remote Retrieve, while another operates only on the private network. Both could still undertake Witness Service responsibilities if required by their network. Whether a service is available at a given time and whether a requester is authorized are separate from a node's role.

For example, a participant could discover that a Co-Host offers Remote Retrieve and send a request to query a Ripple validator. The Co-Host checks the request against its capabilities and network policy, accepts or declines it, performs accepted work when able, and returns a result message. A one-time query is an initial possibility. A later request might remain active for an agreed period and return updates, consistent with the [Remote Query and Witness discussion](Network-Ownership-Channels-and-Witness-Discussion-2026-12-15.md).

Network participation can make a node eligible to request services without automatically authorizing every operation. An owner might allow participants to request a public validator query but restrict writes to a Host's store or particular data exchanges. A service advertisement could describe offered operations and limits; the Host or Co-Host still checks the specific request against applicable network and service policy. Discovery visibility, request permissions, storage access and disclosure require their own rules.

For the user's earlier Quality of Service idea, a Remote Retrieve service could advertise supported evaluation intervals or other limits, such as every second, minute or hour. A requester could ask for a cadence, and an acceptance could report the effective cadence and duration. The exact negotiation, availability and behavior when a node is offline are open. This meaning of QoS does not itself imply an operating-system or network-traffic priority.

## Questions for later design

Define how service advertisements are authenticated and scoped, which nodes can see them, and how stale availability is presented. Define who may request each task, what a service may access, the operation and result identities, request and response delivery, resource limits, errors, cancellation, expiry, retries and duplicate handling. For recurring requests, decide how long they remain active, how the effective cadence is agreed, and what happens after disconnection or restart. Saving data or performing an exchange needs explicit destination, authorization and retention rules.

Requests and results may use ordinary Beakr messaging, but receipt of a message must not by itself authorize executing arbitrary code or changing data. The precise commands, supported operations, transport and persistence are future design work. An IMAP-inspired retrieval operation, if pursued, need not mean implementing full IMAP or depending on cloud infrastructure.
