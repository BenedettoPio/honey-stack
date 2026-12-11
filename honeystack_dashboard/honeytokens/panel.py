"""Dichiara il pannello: il nome che si vede nel menu, lo slug (la parte
dell'indirizzo) e il permesso."""
import horizon


class Pannello(horizon.Panel):
    name = "Honeytoken"
    slug = "honeytokens"
    # visibile solo se il servizio di Honey-Stack e' nel catalogo
    permissions = ("openstack.services.deception",)
